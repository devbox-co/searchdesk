module SeoWorkflows
  class EvidenceBundle
    include Rails.application.routes.url_helpers

    LIMIT = 100
    EVIDENCE_PATH = %r{\A(?:/(?:source_snapshots|seo_workflows/competitor_(?:ad_)?capture)/[1-9]\d*|/site_audit\?run=[1-9]\d*|/rankings\?day=\d{4}-\d{2}-\d{2}&device=(?:desktop|mobile)&source=local)\z}

    def initialize(site)
      @site = site
    end

    def build(vault: false)
      exports = @site.source_snapshots.where(provider: EvidenceImport::PROVIDER)
        .where("metrics->>'host' = ?", @site.host).order(observed_on: :desc, id: :desc)
      runs = @site.seo_workflow_runs.where(site_host: @site.host, status: %w[complete approved delivered])
        .order(period_on: :desc, id: :desc)
      if vault
        # The vault stores structured M2, M3 and E3 evidence in dedicated sections.
        # Exclude the unstructured receipts and reply prose from its JSON payload.
        exports = exports.where("COALESCE(metrics->>'kind', '') NOT IN (?)",
          ["review_activity", "reviews", "review_queue", TrustpilotReviews::KIND, "profile_fields", "citation_audit"])
        runs = runs.where.not(template_key: %w[M2 E2 M3 E3])
      end
      {
        "schema" => "searchdesk-seo-evidence-v1",
        "site_host" => @site.host,
        "site_scope" => OpenSSL::HMAC.hexdigest("SHA256",
          Rails.application.key_generator.generate_key("seo-brain-export", 32), "#{@site.workspace_id}:#{@site.id}"),
        "generated_at" => Time.current.iso8601(6),
        "includes_at_most_per_section" => LIMIT,
        "sources" => exports.limit(LIMIT).map do |source|
          {
            "title" => source.title, "observed_on" => source.observed_on.iso8601, "reference" => source.external_id,
            "observations" => source.metrics.except("host")
          }
        end,
        "maps_grids" => LocalFalcon::GeogridExport.scope(@site).order(observed_on: :desc, id: :desc)
          .limit(LocalFalcon::GeogridExport::LIMIT).filter_map { |snapshot| LocalFalcon::GeogridExport.entry(snapshot) },
        "reports" => runs.limit(LIMIT).filter_map { |run| report_entry(run) }
      }
    end

    private

    def report_entry(run)
      rows = run.result
      entry = { "template" => run.template_key, "period_on" => run.period_on.iso8601, "status" => run.status }
      entry["report_path"] = seo_workflow_path(run) if %w[R1 R2 R3 R4].include?(run.template_key)
      if run.template_key == "R3"
        rows = Rollup.visible_rows(@site, rows)
        return if rows.empty?

        summary = Rollup.summary(rows)
        summary["locations"] = summary.fetch("locations").map do |location|
          location.except("id", "report_id").merge("report_path" => ("/seo_workflows/#{location['report_id']}" if location["report_id"])).compact
        end
        entry["rollup"] = summary
      end
      if run.template_key == "R4" && (review = rows.find { |row| row["quarterly_review"] }&.fetch("quarterly_review"))
        entry["quarterly_review"] = review.merge(
          "competitors" => review.fetch("competitors").map { |row| export_row(row) },
          "ai_evidence" => review.fetch("ai_evidence").map { |row| export_row(row) }
        )
      end
      if run.template_key == "R2" && (monthly = rows.find { |row| row["monthly_performance"] })
        entry["monthly_performance"] = monthly.fetch("monthly_performance")
      end
      if run.template_key == "R1" && (weekly = rows.find { |row| row["weekly_performance"] })
        entry["weekly_performance"] = weekly.fetch("weekly_performance")
      end
      entry.merge("evidence" => rows.map { |row| export_row(row) })
    end

    def export_row(row)
      result = row.slice("source", "text")
      result["source_path"] = row["path"] if EVIDENCE_PATH.match?(row["path"].to_s)
      result["comparison_path"] = row["baseline_path"] if EVIDENCE_PATH.match?(row["baseline_path"].to_s)
      if row["approval_path"].to_s.match?(%r{\A/seo_workflows/profile_edits/[1-9]\d*\z})
        result["approval_path"] = row["approval_path"]
      end
      result
    end
  end
end
