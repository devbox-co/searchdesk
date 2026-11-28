module SeoWorkflows
  class BrainSourceNotes
    include Rails.application.routes.url_helpers

    LIMIT = 100
    IMPORT_KINDS = EvidenceImport::KINDS.except("review_activity", "review_queue", TrustpilotReviews::KIND,
      "profile_fields", "citation_audit").freeze
    CATALOGUE = { "gsc" => "Search Console import", "ga4" => "Analytics import", "semrush" => "Semrush import" }.freeze
    CATALOGUE_METRICS = { "clicks" => "Clicks", "impressions" => "Impressions", "sessions" => "Sessions",
      "users" => "Users", "conversions" => "Conversions", "position" => "Position" }.freeze
    LSA_COVERAGE = {
      "matched" => "The tracked listing was matched in the saved sample.",
      "ambiguous" => "Multiple returned ads could match the tracked listing.",
      "no_verified_match" => "No returned ad matched the verified listing.",
      "no_ads_returned" => "The saved search returned no ads."
    }.freeze

    def initialize(site, as_of:)
      @site = site
      @scope = SourceSnapshot.visible_for(site).where(observed_on: ..as_of)
      @bound = @scope.where("metrics->>'host' = ?", site.host)
    end

    def build
      sources = [
        @bound.where(provider: EvidenceImport::PROVIDER).where("metrics->>'kind' IN (?)", IMPORT_KINDS.keys),
        @scope.catalogue_imports.where("metrics->>'host' IS NULL OR metrics->>'host' = ?", @site.host),
        @bound.where(provider: LocalSeoData::Collection::PROVIDER)
          .where("metrics->>'kind' = ? AND metrics->>'state' IN ('captured', 'unconfirmed')", LocalSeoData::Collection::KINDS.fetch("M4")),
        @bound.where(provider: AiVisibilitySample::PROVIDER).where("metrics->>'status' IN ('captured', 'unconfirmed', 'cancelled')"),
        @bound.where(provider: AiVisibilityCycle::PROVIDER).where("metrics->>'status' = 'complete'"),
        @bound.where(provider: PageComparison::PROVIDER).where("metrics->>'status' IN ('complete', 'partial', 'unavailable', 'cancelled')"),
        @bound.where(provider: CompetitorReviews::PROVIDER)
          .where("metrics->>'kind' = ? AND metrics->>'state' IN ('captured', 'unconfirmed', 'cancelled')", CompetitorReviews::KIND)
      ].reduce(&:or)

      sources.order(observed_on: :desc, id: :desc).limit(LIMIT).map do |snapshot|
        label, captured, gaps = describe(snapshot)
        { "id" => snapshot.id, "date" => snapshot.observed_on.iso8601, "label" => label,
          "source_path" => source_snapshot_path(snapshot), "captured" => captured, "gaps" => gaps }
      end
    end

    private

    def describe(snapshot)
      metrics = snapshot.metrics
      case snapshot.provider
      when EvidenceImport::PROVIDER then imported(metrics)
      when AiVisibilitySample::PROVIDER then ai_sample(snapshot)
      when AiVisibilityCycle::PROVIDER then ai_cycle(snapshot)
      when PageComparison::PROVIDER then pages(snapshot)
      when CompetitorReviews::PROVIDER then competitor_reviews(snapshot)
      when LocalSeoData::Collection::PROVIDER then local_services(metrics)
      else
        [CATALOGUE.fetch(snapshot.provider), measurements(metrics, CATALOGUE_METRICS),
          ["Coverage is limited to the archived export. Complete period coverage was not confirmed."]]
      end
    end

    def imported(metrics)
      facts = measurements(metrics, { "export_rows" => "Rows supplied", "rated_rows" => "Rows with a rating",
        "average_rating" => "Average rating", "ranked_samples" => "Ranked samples", "top_three_samples" => "Top-three samples",
        "directory_rows" => "Directory rows", "rows_with_reported_status" => "Rows with a reported status" })
      [IMPORT_KINDS.fetch(metrics.fetch("kind")), facts,
        ["Coverage is limited to the supplied export. Searchdesk has no independent completeness check for this receipt."]]
    end

    def ai_sample(snapshot)
      metrics = snapshot.metrics
      engine = AiVisibilitySample::LABELS.fetch(metrics["engine"], "Unknown engine")
      facts = ["Engine · #{engine}"]
      gaps = []
      status = AiVisibilitySample.status_text(snapshot)
      (AiVisibilitySample.measured?(snapshot) ? facts : gaps) << status
      mention_measured = metrics["status"] == "captured" && metrics.dig("brand_mention", "status").in?(%w[mentioned not_mentioned])
      (mention_measured ? facts : gaps) << BrandMentions.status_text(snapshot)
      ["AI visibility sample", facts, gaps]
    end

    def ai_cycle(snapshot)
      facts, gaps = AiVisibilityCycle.new(snapshot).rows.partition { |row| !row.fetch("text").match?(/coverage gap/i) }
      format = ->(rows) { rows.map { |row| "#{row.fetch('source')} · #{row.fetch('text')}" } }
      ["Scheduled AI visibility check", format.call(facts), format.call(gaps)]
    end

    def pages(snapshot)
      metrics = snapshot.metrics
      facts = []
      gaps = []
      status = PageComparison.status_text(snapshot)
      (metrics["status"] == "complete" ? facts : gaps) << status
      render = PageComparison.render_coverage(snapshot)
      if render
        (metrics.fetch("pages").values.count { |page| page.dig("render", "status") == "complete" } == PageComparison::SIDES.size ? facts : gaps) << render
      else
        gaps << "No JavaScript render was saved for either page."
      end
      ["Rendered page comparison", facts, gaps]
    end

    def local_services(metrics)
      facts = measurements(metrics, { "ad_rows" => "Returned ads", "listing_position" => "Matched listing position" })
      facts << "Sandbox sample." if metrics["sandbox"]
      gaps = []
      finding = LSA_COVERAGE[metrics["coverage"]]
      if metrics["state"] == "captured" && finding
        (metrics["coverage"] == "matched" ? facts : gaps) << finding
        gaps << "The saved response has no complete top-three sample." if metrics["top_three"].blank?
      else
        gaps << "No confirmed ad response was saved."
      end
      ["Local Services Ads sample", facts, gaps]
    end

    def competitor_reviews(snapshot)
      metrics = snapshot.metrics
      status = CompetitorReviews.status(snapshot)
      return ["Competitor Google review sample", [], [status]] unless metrics["state"] == "captured"

      facts = [status, *measurements(metrics, { "reviews_sampled" => "Reviews sampled", "reviews_reported" => "Reviews reported" })]
      expected = 5
      complete = Array(metrics["records"]).count { |week| week["complete_coverage"] == true }
      gaps = []
      gaps << "Complete coverage was recorded for #{complete} of #{expected} reporting weeks." if complete < expected
      ["Competitor Google review sample", facts, gaps]
    end

    def measurements(metrics, labels)
      labels.filter_map do |key, label|
        value = metrics[key]
        "#{label} · #{value}" if value.is_a?(Numeric) && value.finite? && value >= 0
      end
    end
  end
end
