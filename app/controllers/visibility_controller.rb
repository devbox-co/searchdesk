class VisibilityController < ApplicationController
  before_action :no_store

  def maps
    today = Time.current.in_time_zone(current_site.time_zone).to_date
    @visibility_map = LocalFalcon::VisibilityMap.new(site: current_site, through: today, report_id: params[:map_scan])
    @guide = SeoWorkflows::SetupGuide.new(current_site, owner: workspace_owner?, workflow: "M1")
    @weekly_movement = SeoWorkflowRun.workflow_history(current_site, "M1").first
  end

  def ai
    @key, @section = "M5", :ai
    @guide = SeoWorkflows::SetupGuide.new(current_site, owner: workspace_owner?, workflow: "M5")
    show_workflow
  end

  def local_services_ads
    @key, @section = "M4", :ads
    @recovery_series = Tracking::SerpEvidenceRecovery.available_series(current_site, feature: @key) if workspace_owner?
    show_workflow
  end

  def competitors
    @key, @section = "P2", :competitors
    @recovery_series = Tracking::SerpEvidenceRecovery.available_series(current_site, feature: @key) if workspace_owner?
    show_workflow
  end

  private

  def show_workflow
    @label, @description = SeoToolsHelper::TOOL_GROUPS.fetch("visibility").last.fetch(@key).first(2)
    @history = SeoWorkflowRun.workflow_history(current_site, @key).limit(12).to_a
    render :workflow
  end
end
