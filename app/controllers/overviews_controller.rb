class OverviewsController < ApplicationController
  skip_before_action :require_authentication, :require_site, if: :public_homepage?

  def show
    return render("public_pages/home", layout: "public_pages") if public_homepage?

    # Older dashboard bookmarks can include filters for the rankings table.
    ranking_filters = params.permit(:source, :device, :day, :campaign)
    return redirect_to rankings_path(ranking_filters.to_h) if ranking_filters.present?
    return redirect_to setup_guide_path if can_manage_site? && current_site.setup_tour_pending?

    @today = Time.current.in_time_zone(current_site.time_zone).to_date
    @metric = params[:metric] == "impressions" ? "impressions" : "clicks"
    @device = params[:rank_device] == "desktop" ? "desktop" : "mobile"
    @performance = SearchConsole::PerformanceOverview.new(current_site)
    @daily = @performance.series(@metric)
    @rank_rows = Tracking::Dashboard.rows(site: current_site, date: @today, device: @device)
    @visibility_map = LocalFalcon::VisibilityMap.new(site: current_site, through: @today, report_id: params[:map_scan])
    @latest_audit = SiteAudit.where(site: current_site, host: current_site.host).order(created_at: :desc, id: :desc).first
    @weekly_report = SeoWorkflowRun.for_current_site(current_site).where(template_key: "R1", run_key: "", status: "complete")
      .order(period_on: :desc, id: :desc).first
    @latest_brief = AiRun.published_briefs_for(site: current_site, user: current_user, limit: 1).first
    if workspace_owner?
      @pending_workflow_reviews = SeoWorkflowRun.for_current_site(current_site).awaiting_owner_review.limit(3).to_a
    end
    no_store
  end

  private

  def public_homepage?
    request.path == root_path && current_user.nil?
  end
end
