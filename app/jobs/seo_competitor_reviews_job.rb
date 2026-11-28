class SeoCompetitorReviewsJob < ApplicationJob
  def perform(snapshot_id)
    snapshot = SourceSnapshot.find_by(id: snapshot_id)
    SeoWorkflows::CompetitorReviews.advance(snapshot) if snapshot
  end
end
