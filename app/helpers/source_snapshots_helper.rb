module SourceSnapshotsHelper
  EVIDENCE_SOURCE_NAMES = {
    "gsc" => "Google Search Console",
    "ga4" => "Google Analytics 4",
    "semrush" => "Semrush"
  }.freeze

  def evidence_source_name(provider)
    EVIDENCE_SOURCE_NAMES.fetch(provider, provider)
  end
end
