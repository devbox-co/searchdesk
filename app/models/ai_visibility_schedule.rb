class AiVisibilitySchedule < ApplicationRecord
  belongs_to :site
  belongs_to :approved_by, class_name: "User"

  def self.approve!(site:, owner_id:, revision:)
    site.with_lock do
      settings = SeoWorkflows::AiVisibilitySample.monitor_settings(site)
      unless settings && settings.fetch(:revision) == revision &&
          site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
        raise SeoWorkflows::AiVisibilitySample::Unavailable, "Review the approved question, market and enabled engines first."
      end

      schedule = find_or_initialize_by(site: site)
      unless schedule.enabled? && schedule.persisted? && schedule.site_host == site.host &&
          schedule.settings_revision == revision && schedule.approved_by_id == owner_id
        schedule.update!(site_host: site.host, approved_by_id: owner_id, settings_revision: revision,
          approval_revision: SecureRandom.uuid, enabled: true, paused_reason: nil,
          next_due_on: Time.current.utc.to_date.next_month.beginning_of_month)
      end
      schedule
    end
  end

  def self.approved?(site, owner_id, revision, settings)
    settings && exists?(site: site, site_host: site.host, enabled: true, approved_by_id: owner_id,
      approval_revision: revision, settings_revision: settings.fetch(:revision))
  end

  def dispatch!(now:)
    return if now.utc.hour < 8

    self.class.transaction do
      # Reservations share the same advisory lock as all DataForSEO task budgets.
      Tracking::DataForSeoBudget.lock!
      site.with_lock do
        reload
        day = now.utc.to_date
        next unless enabled? && next_due_on <= day

        settings = SeoWorkflows::AiVisibilitySample.monitor_settings(site)
        unless site.host == site_host && settings&.fetch(:revision) == settings_revision &&
            site.workspace.memberships.exists?(user_id: approved_by_id, role: "owner")
          update!(enabled: false, paused_reason: "approval_changed")
          next
        end

        cycle = SeoWorkflows::AiVisibilityCycle.start!(self, settings, missed: next_due_on < day)
        update!(next_due_on: next_due_on.next_month)
        cycle
      end
    end
  rescue ActiveRecord::RecordNotFound
    raise if self.class.exists?(id)
  end
end
