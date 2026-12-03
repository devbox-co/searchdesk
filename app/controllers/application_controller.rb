class ApplicationController < ActionController::Base
  include Authentication

  before_action :restrict_analytics_review_workspace

  private

  def restrict_analytics_review_workspace
    return unless Analytics::Client.review_workspace?(current_membership&.workspace_id)
    return if %w[analytics sessions].include?(controller_path)
    return if request.get? && %w[overviews integrations source_snapshots public_pages].include?(controller_path)

    head :forbidden
  end
end
