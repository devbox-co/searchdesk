module SeoWorkflows
  class TaskState
    def initialize(site, runs: nil)
      @site = site
      @runs = runs || SeoWorkflowRun.for_current_site(site).where(run_key: "")
    end

    def latest
      @latest ||= @runs.latest_by_template.index_by(&:template_key)
    end

    def scheduled
      @scheduled ||= @site.seo_workflow_schedules.pluck(:template_key).to_set
    end

    def schedule_label(template)
      return "On demand" if template.cadence == :on_demand
      return "Schedule off" unless scheduled.include?(template.key)

      paid_schedule?(template.key) ? "Live schedule on" : "Schedule on for saved evidence"
    end

    def paid_schedule?(key)
      LocalSeoData::Collection.scheduled?(@site, key)
    end

    def collection(key)
      (@collections ||= {}).fetch(key) do
        @collections[key] = LocalSeoData::Collection.approval_details(@site, key)
      end
    end

    def period(template)
      day = Time.current.in_time_zone(@site.time_zone).to_date
      template.period_on(day) || day
    end
  end
end
