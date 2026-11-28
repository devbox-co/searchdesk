class ReportsController < ApplicationController
  PERIODS = {
    "weekly" => ["R1", "Weekly"],
    "monthly" => ["R2", "Monthly"],
    "locations" => ["R3", "All locations"],
    "quarterly" => ["R4", "Quarterly"]
  }.freeze

  def show
    @period = PERIODS[params[:period]]
    return head :not_found if params[:period].present? && !@period

    if @period
      @history = SeoWorkflowRun.workflow_history(current_site, @period.first).limit(24).to_a
      if @period.first == "R3"
        @rollup_ready = current_site.seo_workflow_rollup_enabled? &&
          current_workspace.sites.where(seo_workflow_rollup_enabled: true).count >= 2
      end
    else
      @latest_runs = SeoWorkflowRun.for_current_site(current_site).where(run_key: "", template_key: PERIODS.values.map(&:first))
        .latest_by_template.index_by(&:template_key)
    end
    no_store
  end
end
