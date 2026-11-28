class WebsiteController < ApplicationController
  def content
    @drafts = SeoWorkflowRun.workflow_history(current_site, "E4").limit(12).to_a
    @comparisons = SeoWorkflows::PageComparison.scope(current_site).order(observed_on: :desc, id: :desc).limit(5)
    no_store
  end
end
