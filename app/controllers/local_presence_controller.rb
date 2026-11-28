class LocalPresenceController < ApplicationController
  before_action :no_store

  def show
    @latest_runs = SeoWorkflowRun.for_current_site(current_site).where(run_key: "", template_key: %w[M2 M3 E3])
      .latest_by_template.index_by(&:template_key)
    @open_citations = SeoWorkflows::CitationChecklist.new(current_site).entries.count { |entry| !entry.confirmed }
  end

  def reviews
    @history = SeoWorkflowRun.workflow_history(current_site, "M2").limit(12).to_a
    if workspace_owner?
      @google_connected = current_site.business_profile_connection&.connected?
      @pending_replies = SeoWorkflowRun.for_current_site(current_site).awaiting_owner_review.where(template_key: "E2").limit(12)
    end
  end

  def profile
    @history = SeoWorkflowRun.workflow_history(current_site, "M3").limit(12).to_a
    @posts = SeoWorkflowRun.workflow_history(current_site, "E1").limit(12).to_a
    @baseline = BusinessProfileEditApproval.latest_baseline(current_site) if workspace_owner?
  end
end
