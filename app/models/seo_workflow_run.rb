class SeoWorkflowRun < ApplicationRecord
  belongs_to :site
  has_one :report_delivery, class_name: "SeoWorkflowReportDelivery", dependent: :delete
  belongs_to :reviewed_by, class_name: "User", optional: true
  belongs_to :delivered_by, class_name: "User", optional: true

  serialize :review_binding, coder: JSON, type: Hash
  encrypts :review_binding
  self.filter_attributes += [:review_binding]

  after_save :record_notification, if: :saved_change_to_status?
  after_save :record_ai_visibility_alert, if: -> { template_key == "M5" && status == "complete" && saved_change_to_result? }
  after_save :record_maps_alerts, if: -> { template_key == "M1" && status == "complete" && saved_change_to_result? }

  REVIEW_WINDOW = 72.hours
  REVIEW_TRANSITIONS = { "approve" => "approved", "reject" => "rejected" }.freeze

  scope :for_current_site, ->(site) { where(site: site, site_host: site.host) }
  scope :workflow_history, ->(site, key) {
    for_current_site(site).where(template_key: key, run_key: "").order(period_on: :desc, id: :desc)
  }
  scope :latest_by_template, -> {
    select(Arel.sql("DISTINCT ON (template_key) seo_workflow_runs.*"))
      .order(:template_key, period_on: :desc, id: :desc)
  }
  scope :awaiting_owner_review, ->(now = Time.current) {
    where(status: "awaiting_approval").where("updated_at > ?", now - REVIEW_WINDOW).order(:updated_at, :id)
  }

  def self.generate!(site:, template:, day:, now: Time.current)
    raise ArgumentError, "Template is unavailable" unless template.available?

    identity = { template_key: template.key, period_on: day, site_host: site.host, run_key: "" }
    record = site.seo_workflow_runs.find_by(identity) || site.seo_workflow_runs.create_or_find_by!(identity) do |run|
      run.assign_attributes(report_attributes(site: site, template: template, day: day, now: now))
    end
    if record.status == "missing_evidence"
      record.with_lock do
        next unless record.status == "missing_evidence" && record.site_host == site.host

        attributes = report_attributes(site: site, template: template, day: day, now: now)
        record.update!(attributes) unless attributes[:result].empty?
      end
    end
    record
  end

  def self.report_attributes(site:, template:, day:, now:)
    result = SeoWorkflows::Report.new(site: site, template: template, day: day, now: now).rows
    status = if result.empty?
      "missing_evidence"
    elsif template.tier == :autonomous
      "complete"
    else
      "awaiting_approval"
    end
    { result: result, status: status }
  end
  private_class_method :report_attributes

  def refresh_maps_report!(now: Time.current)
    with_lock do
      next unless template_key == "M1" && status == "complete" && site.reload.host == site_host

      rows = SeoWorkflows::Report.new(site: site, template: template, day: period_on, now: now).rows
      if rows.present? && rows != result
        update!(result: rows)
      else
        touch
      end
    end
  end

  def refresh_weekly_report!(now: Time.current)
    with_lock do
      next unless template_key == "R1" && status == "complete" && site.reload.host == site_host

      rows = SeoWorkflows::Report.new(site: site, template: template, day: period_on, now: now).rows
      update!(result: rows) if rows.any? && result != rows
    end
  end

  def refresh_review_report!(now: Time.current)
    with_lock do
      next unless template_key == "M2" && status == "complete" && site.reload.host == site_host

      rows = SeoWorkflows::Report.new(site: site, template: template, day: period_on, now: now).rows
      update!(result: rows) if rows.any? && result != rows
    end
  end

  def refresh_ai_visibility_report!(now: Time.current)
    with_lock do
      next unless template_key == "M5" && status == "complete" && site.reload.host == site_host

      rows = SeoWorkflows::Report.new(site: site, template: template, day: period_on, now: now).rows
      update!(result: rows) if rows != result
    end
  end

  def refresh_rollup!(now: Time.current)
    with_lock do
      next unless template_key == "R3" && site.reload.host == site_host

      rows = SeoWorkflows::Rollup.new(site: site, day: period_on, now: now).rows
      update!(result: rows, status: rows.empty? ? "missing_evidence" : "complete") if result != rows
    end
  end

  def template = SeoWorkflows::Catalogue.fetch(template_key)

  def review_deadline = updated_at + REVIEW_WINDOW

  def effective_status(now: Time.current)
    if status == "awaiting_approval" && review_deadline <= now
      "expired"
    else
      status
    end
  end

  def landing_page_draft? = template_key == "E4"

  def refreshable_evidence_draft? = landing_page_draft? || template_key == "R2"

  def business_profile_post? = template_key == "E1"

  def live_review_reply? = template_key == "E2" && run_key.present?

  def active_review_binding(now: Time.current)
    review_binding if live_review_reply? && created_at > now - SeoWorkflows::ReviewReply::RETENTION && review_binding.present?
  end

  def forget_review!
    update_columns(review_binding: nil, run_key: "expired-#{id}")
  end

  def draft_revision
    Digest::SHA256.hexdigest(result.to_json) if refreshable_evidence_draft? || business_profile_post? || live_review_reply?
  end

  def update_review_reply!(user:, revision:, text:)
    with_lock do
      next false unless live_review_reply? && active_review_binding && effective_status == "awaiting_approval" &&
        authorised_owner?(user) && revision == draft_revision

      unless SeoWorkflows::ReviewReply.valid_text?(text)
        raise SeoWorkflows::ReviewReply::Unavailable, "Enter a reply of 1 to 1,500 characters."
      end

      update!(result: [result.first.merge("text" => text)]) if result.first["text"] != text
      true
    end
  end

  def update_business_profile_post!(index:, user:, revision:, **details)
    with_lock do
      next false unless business_profile_post? && effective_status == "awaiting_approval" && authorised_owner?(user)
      next false unless revision == draft_revision && index && index >= 0 && result[index]

      additions = SeoWorkflows::BusinessProfilePost.details(**details)
      updated = result.dup
      updated[index] = result[index].except("photo_urls", "call_to_action").merge(additions)
      update!(result: updated) if updated != result
      true
    end
  end

  def refresh_evidence_draft!(user:, now: Time.current)
    with_lock do
      next false unless refreshable_evidence_draft? && effective_status(now: now) == "awaiting_approval" && authorised_owner?(user)

      refreshed = SeoWorkflows::Report.new(site: site.reload, template: template, day: period_on, now: now).rows
      next false if refreshed.empty? || refreshed == result

      update!(result: refreshed)
    end
  end

  def review!(decision:, user:, revision: nil, now: Time.current)
    with_lock do
      next false unless REVIEW_TRANSITIONS.key?(decision) && effective_status(now: now) == "awaiting_approval"
      next false unless authorised_owner?(user)
      next false if draft_revision && revision != draft_revision
      if live_review_reply? && decision == "approve"
        next false unless active_review_binding(now: now) && SeoWorkflows::ReviewReply.valid_text?(result.first["text"])
      end

      update!(status: REVIEW_TRANSITIONS.fetch(decision), reviewed_by: user, reviewed_at: now)
    end
  end

  def record_delivery!(user:, now: Time.current)
    with_lock do
      next false unless approved_for_delivery_by?(user) && !report_delivery

      update!(status: "delivered", delivered_by: user, delivered_at: now)
    end
  end

  def approved_for_delivery_by?(user)
    template.tier == :notify && status == "approved" && authorised_owner?(user)
  end

  def check_review_window!(now: Time.current)
    with_lock do
      next unless status == "awaiting_approval" && site.host == site_host

      if effective_status(now: now) == "expired"
        update!(status: "expired")
      elsif updated_at + 48.hours <= now
        SeoWorkflowNotification.record!(run: self, kind: "reminder")
      end
    end
  end

  private

  def record_notification
    return unless SeoWorkflowNotification::MESSAGES.key?(status)
    return if template_key == "M1" && status == "complete" && result.any? { |row| row["maps_alert_key"] }

    return if template_key == "M5" && status == "complete" && result.any? { |row| row["citation_drop"] }

    kind = status == "complete" && result.any? { |row| row["attention"] == true } ? "attention" : status
    SeoWorkflowNotification.record!(run: self, kind: kind)
  end

  def record_ai_visibility_alert
    SeoWorkflowNotification.record!(run: self, kind: "ai_citation_drop") if result.any? { |row| row["citation_drop"] }
  end

  def record_maps_alerts
    result.filter_map { |row| row["maps_alert_key"] }.each do |key|
      SeoWorkflowNotification.record!(run: self, kind: "maps_visibility", comparison_key: key)
    end
  end

  def authorised_owner?(user)
    current_site = Site.find(site_id)
    current_site.host == site_host && Membership.exists?(workspace_id: current_site.workspace_id, user: user, role: "owner")
  end
end
