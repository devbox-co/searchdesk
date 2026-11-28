class ProspectAuditCitationJob < ApplicationJob
  def perform(id)
    audit = ProspectAudit.find_by(id: id)
    return unless audit
    return dataforseo_citations(audit) if audit.citation_provider == "dataforseo"

    payload = LocalSeoData::ProspectCitations.claim(audit)
    return unless payload

    sandbox = ENV["LOCALSEODATA_API_KEY"].to_s.start_with?("sk_test_")
    data = LocalSeoData::Client.new.collect("E3", payload)
    report = LocalSeoData::Citations.summarize(data).merge("sandbox" => sandbox)
    ProspectAudit.where(id: id, citation_status: "submitting")
      .update_all(citation_status: "complete", citation_report: report, updated_at: Time.current)
  rescue LocalSeoData::Client::Unavailable, Tracking::DataForSeo::Unavailable
    ProspectAudit.where(id: id, citation_status: "submitting")
      .update_all(citation_status: "unconfirmed", updated_at: Time.current)
  end

  private

  def dataforseo_citations(audit)
    query, scope, inputs = Tracking::ProspectSearch.claim(audit, "citations")
    return unless scope

    items = Tracking::DataForSeo.new.prospect_serp(keyword: query, location_code: scope.fetch("location_code"))
    report = Tracking::ProspectSearch.citation_summary(items, scope, audit, inputs)
    ProspectAudit.where(id: audit.id, citation_status: "submitting")
      .update_all(citation_status: "complete", citation_report: report, updated_at: Time.current)
  end
end
