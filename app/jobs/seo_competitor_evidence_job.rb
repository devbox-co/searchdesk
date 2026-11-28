class SeoCompetitorEvidenceJob < ApplicationJob
  def perform(site_id, series_id, owner_id, feature = "P2")
    site = Site.find_by(id: site_id)
    return [] unless site && feature.in?(%w[P2 P2_ADS])

    Tracking::SerpEvidenceRecovery.call(site: site, series_id: series_id, owner_id: owner_id, feature: feature)
  end
end
