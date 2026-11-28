class LocalFalconScanSchedule < ApplicationRecord
  belongs_to :site
  belongs_to :keyword
  belongs_to :approved_by, class_name: "User"

  FREQUENCIES = { "daily" => 1, "weekly" => 7, "fortnightly" => 14 }.freeze
  CREDIT_WINDOW = 30
  MAX_CREDITS = LocalFalcon::ScanCollection::SIZES.max**2 * CREDIT_WINDOW

  OUTCOMES = {
    "queued" => "Scan queued",
    "credit_limit" => "Skipped because the 30-day credit limit was reached",
    "daily_request" => "Skipped because this site already requested a scan that day",
    "missed" => "Missed dates skipped",
    "approval_changed" => "Paused because the connection, keyword or approving owner changed",
    "paused" => "Paused by a workspace owner",
    "queue_failed" => "Scan could not be queued. Its credit reservation was retained."
  }.freeze

  def outcome_label = OUTCOMES[last_outcome]

  def self.approve!(site:, owner_id:, connection_revision:, keyword_id:, size:, radius:, frequency:, first_on:, credit_limit:)
    size, radius = LocalFalcon::ScanCollection.settings(size, radius)
    start_date = Date.iso8601(first_on.to_s) if first_on.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
    credits = Integer(credit_limit.to_s, 10, exception: false)
    site.with_lock do
      today = Time.current.in_time_zone(site.time_zone).to_date
      unless start_date && start_date > today && start_date <= today + 90
        raise LocalFalcon::ScanCollection::Unavailable, "Choose a first scan date between tomorrow and 90 days from now."
      end
      unless FREQUENCIES.key?(frequency) && credits&.between?(size**2, MAX_CREDITS)
        raise LocalFalcon::ScanCollection::Unavailable, "Choose a frequency and a credit limit that covers at least one scan."
      end
      revision = LocalFalcon::ScanCollection.revision(site)
      unless revision && revision == connection_revision && site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
        raise LocalFalcon::ScanCollection::Unavailable, "Verify the current Local Falcon location before approving a schedule."
      end
      keyword = LocalFalcon::ScanCollection.tracked_keyword!(site, keyword_id)
      schedule = find_or_initialize_by(site: site)
      schedule.update!(keyword: keyword, keyword_phrase: keyword.phrase, approved_by_id: owner_id,
        connection_revision: revision, approval_revision: SecureRandom.uuid, grid_size: size, radius: radius,
        frequency: frequency, credit_limit: credits, next_due_on: start_date, enabled: true,
        last_outcome: nil, last_checked_on: nil)
      site.seo_workflow_schedules.create_or_find_by!(template_key: "M1")
      schedule
    end
  rescue Date::Error
    raise LocalFalcon::ScanCollection::Unavailable, "Choose a valid date for the first scan."
  end

  def self.pause!(site)
    site.with_lock do
      find_by(site: site, enabled: true)&.update!(enabled: false, last_outcome: "paused")
    end
  end

  def self.approved_receipt?(site, metrics)
    return true unless metrics["schedule_revision"]

    exists?(site: site, enabled: true, approval_revision: metrics["schedule_revision"])
  end

  def credits_reserved(on)
    records = site.source_snapshots.where(provider: LocalFalcon::ScanCollection::PROVIDER,
      observed_on: (on - (CREDIT_WINDOW - 1))..on).where("metrics ? 'schedule_revision'")
    records.pick(Arel.sql("COALESCE(SUM((metrics->>'credits')::integer), 0)")).to_i
  end

  def dispatch!(now: Time.current)
    receipt = site.with_lock do
      reload
      local = now.in_time_zone(site.time_zone)
      day = local.to_date
      next unless enabled? && local.hour >= 8 && next_due_on <= day

      unless LocalFalcon::ScanCollection.revision(site) == connection_revision &&
          site.workspace.memberships.exists?(user_id: approved_by_id, role: "owner") &&
          site.keywords.exists?(id: keyword_id, phrase: keyword_phrase)
        update!(enabled: false, last_checked_on: day, last_outcome: "approval_changed")
        next
      end

      outcome, scan = if next_due_on < day
        ["missed", nil]
      elsif LocalFalcon::ScanCollection.daily_receipt(site, day)
        ["daily_request", nil]
      elsif credits_reserved(day) + grid_size**2 > credit_limit
        ["credit_limit", nil]
      else
        ["queued", LocalFalcon::ScanCollection.reserve!(site: site, keyword: keyword, size: grid_size,
          radius: radius.to_f, revision: connection_revision, day: day, schedule_revision: approval_revision, schedule_owner_id: approved_by_id)]
      end
      interval = FREQUENCIES.fetch(frequency)
      following_date = next_due_on + (((day - next_due_on).to_i / interval) + 1) * interval
      update!(next_due_on: following_date, last_checked_on: day, last_outcome: outcome)
      scan
    end
    LocalFalcon::ScanCollection.enqueue!(receipt, approved_by_id) if receipt
  rescue LocalFalcon::ScanCollection::Unavailable
    self.class.where(id: id, approval_revision: receipt.metrics["schedule_revision"],
      last_outcome: "queued", last_checked_on: receipt.observed_on).update_all(last_outcome: "queue_failed", updated_at: Time.current)
  rescue ActiveRecord::RecordNotFound
    raise if self.class.exists?(id)
  end
end
