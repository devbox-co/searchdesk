class SeoAiVisibilityScheduleJob < ApplicationJob
  def perform
    now = Time.current
    AiVisibilitySchedule.where(enabled: true, next_due_on: ..now.utc.to_date)
      .find_each { |schedule| schedule.dispatch!(now: now) }
    SourceSnapshot.where(provider: SeoWorkflows::AiVisibilityCycle::PROVIDER)
      .where("metrics->>'status' = 'pending'").find_each do |cycle|
      next unless cycle.metrics["host"] == cycle.site.host

      SeoWorkflows::AiVisibilityCycle.new(cycle).advance!(now: now)
    end
  end
end
