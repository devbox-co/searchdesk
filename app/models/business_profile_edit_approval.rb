class BusinessProfileEditApproval < ApplicationRecord
  class Unavailable < StandardError; end

  belongs_to :site
  belongs_to :baseline, class_name: "SourceSnapshot"
  belongs_to :approved_by, class_name: "User", optional: true

  WINDOW = 30.days

  def self.readings(site)
    site.source_snapshots.where(provider: [LocalSeoData::Collection::PROVIDER, LocalSeoData::DataForSeoCollection::PROVIDER])
      .where("metrics->>'host' = ? AND metrics->>'kind' = 'gbp_monitor' AND metrics->>'state' = 'captured'", site.host)
  end

  def self.latest_baseline(site, now: Time.current)
    readings(site).where("metrics->>'sandbox' = 'false' AND metrics->>'scope_digest' IS NOT NULL")
      .where(updated_at: (now - WINDOW)..now).order(observed_on: :desc, id: :desc).first
  end

  def self.record!(site:, owner_id:, baseline_id:, field:, expected_value:, clear:)
    unless LocalSeoData::BusinessProfile::LABELS.key?(field)
      raise Unavailable, "Choose a monitored profile field."
    end

    expected = approval_value(field, expected_value, clear)
    site.with_lock do
      now = Time.current
      baseline = latest_baseline(site, now: now)
      unless baseline && baseline.id.to_s == baseline_id && site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
        raise Unavailable, "Reopen Workflow setup and choose a covered field from the latest verified reading."
      end

      before = baseline.metrics.fetch("fields")[field]
      after = LocalSeoData::BusinessProfile.fingerprint(site, field, expected)
      raise Unavailable, "That field or value is unavailable for comparison." unless before && after
      if before["digest"] == after["digest"]
        raise Unavailable, "The expected value already matches the baseline reading."
      end

      create_or_find_by!(site: site, baseline: baseline, field: field, expected_digest: after.fetch("digest")) do |record|
        record.assign_attributes(site_host: site.host, provider: baseline.provider, scope_digest: baseline.metrics.fetch("scope_digest"),
          approved_by_id: owner_id, approved_at: now, before_digest: before.fetch("digest"))
      end
    end
  end

  def self.approval_value(field, raw, clear)
    return nil if clear
    unless raw.is_a?(String) && raw.present? && raw.bytesize <= 12_000
      raise Unavailable, "Enter the exact expected value or select Clear this field."
    end

    case field
    when "categories" then raw.lines.map(&:strip).reject(&:empty?)
    when "hours"
      hours = JSON.parse(raw)
      raise Unavailable, "Enter opening hours as a weekday-to-hours JSON object." unless hours.is_a?(Hash)

      hours
    else raw
    end
  rescue JSON::ParserError
    raise Unavailable, "Enter opening hours as a weekday-to-hours JSON object."
  end
  private_class_method :approval_value
end
