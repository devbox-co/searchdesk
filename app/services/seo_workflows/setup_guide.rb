module SeoWorkflows
  class SetupGuide
    def self.result_status(site, run)
      if run.template_key == "M2"
        receipt = LocalSeoData::Collection.receipt(site, "M2", run.period_on)
        return "Awaiting provider results" if receipt&.metrics&.fetch("host", nil) == site.host &&
          receipt.metrics["state"].in?(%w[collecting submitted])
      end
      if run.template_key == "R3"
        rows = Rollup.visible_rows(site, run.result)
        return "Portfolio unavailable" if rows.empty?
        return "Partial coverage" if Rollup.summary(rows).fetch("coverage") == "partial"
      end
      run.effective_status.humanize
    end

    Entry = Data.define(:inputs, :output, :imports)
    ENTRIES = {
      "M1" => Entry.new("Add tracked keywords and save organic readings. Connect Local Falcon and verify the location to request or import a Google Maps grid.",
        "Weekly position movement by device and Maps pin changes where grids match.", %w[geogrid]),
      "M2" => Entry.new("Ask your operator to bind DataForSEO or Local SEO Data to the exact Place ID. Run the task and check its report for pending collection. You can also import weekly activity, including Trustpilot review summaries.",
        "Weekly review volume and sample coverage, recurring praise and concerns when review text is available, and alerts for drops or low-rated reviews.", ["review_activity", "reviews", TrustpilotReviews::KIND]),
      "M3" => Entry.new("Ask your operator to enable DataForSEO or Local SEO Data for the exact Place ID. Run once to establish a baseline, then enable the daily schedule. Field exports are also supported.",
        "Changed Business Profile fields with links to both readings and any matching owner approval.", %w[profile_fields]),
      "M4" => Entry.new("Use verified Business Profile details and saved DataForSEO searches to check for Local Services Ads. Dedicated scans and paired position exports are also supported.",
        "Weekly position comparison with notifications for significant moves and identifiable new competitors.", %w[lsa_rankings]),
      "M5" => Entry.new("In AI visibility, approve monthly collection for the configured engines, collect an individual sample, or use saved and imported evidence.",
        "Monthly coverage by engine, citation drop alerts and links to both comparable readings.", %w[ai_visibility]),
      "E1" => Entry.new("Import a brief with public service details. Add public photo URLs or a call-to-action link in the pending draft, then review the preview. Connect a verified Business Profile for in-app publishing.",
        "Exact post preview for owner approval and separate publication to the verified profile.", %w[post_brief]),
      "E2" => Entry.new("Choose a current unanswered review from the connected Business Profile, write a reply and approve the preview. You can still import review references and ratings.",
        "Reply draft for owner approval, with a separate publication step for the exact review.", %w[review_queue]),
      "E3" => Entry.new("Import reviewed public directory checks and optional listing links, then preview the current quarter. An operator can also configure Local SEO Data.",
        "Quarterly findings and a prioritised fix checklist. A later comparable audit confirms fixes.", %w[citation_audit citations]),
      "E4" => Entry.new("Assign preferred pages to keywords, run a site audit during the reporting quarter and import a public landing-page brief for copy or schema drafts. Compare a public page on your site with a competitor page for the same service.",
        "Crawl findings and exact drafts for owner review and manual application.", %w[landing_page_brief]),
      "R1" => Entry.new("Save rankings, a Maps scan, a website crawl or a review export for the reporting week.",
        "Week-over-week ranking, Maps and review comparisons, with one next action.", %w[reviews]),
      "R2" => Entry.new("Save rankings, Maps grids, review activity, M5 AI evidence or P2 competitor samples for the reporting month. Have a workspace owner review the report and confirm the recipient if email delivery is configured.",
        "Approved monthly report with optional delivery and a delivery record.", %w[reviews]),
      "R3" => Entry.new("Opt at least two sites in the workspace into the rollup and generate each location’s monthly report (R2). R3 runs from 10 am local time on the first day of the month when scheduled.",
        "Location metrics, priorities, missing reports and recurring issues across the portfolio.", []),
      "R4" => Entry.new("Save rankings, Maps scans, crawls, reviews, M5 AI evidence or P2 competitor samples during the reporting quarter.",
        "90-day trends, wins, issues, competitor and AI evidence, and ranked priorities for the next quarter.", %w[reviews]),
      "P1" => Entry.new("Enter the prospect’s public hostname, business name, market and search term. On the saved prospect report, optionally check directories using its public address and phone. Provider checks require an operator-configured key.",
        "Private prospect report with page findings and optional ranking, review and competitor observations.", %w[prospect]),
      "P2" => Entry.new("Track a keyword and market with DataForSEO. Recover saved ranking evidence in Competitor monitoring. Comparison requires complete local packs from successive months for the same search, market and device.",
        "Monthly report of listing movement, evidence-linked competitor review comparisons and sampled sponsored appearances.", %w[competitors])
    }.freeze

    IMPORT_HEADERS = {
      "geogrid" => "rank",
      "review_activity" => "week_ending,new_reviews,average_rating,unanswered_low_rating,new_one_star",
      TrustpilotReviews::KIND => TrustpilotReviews::HEADERS.join(","),
      "reviews" => "rating",
      "profile_fields" => "field,value",
      "lsa_rankings" => "query,market,position",
      "ai_visibility" => "engine,prompt,market,mentioned,cited",
      "post_brief" => "service,approved_detail",
      "review_queue" => "review_ref,rating",
      "citation_audit" => "directory,listing_key,status,tier,name_match,address_match,phone_match",
      "citations" => "directory,status",
      "landing_page_brief" => "page,heading,paragraph,draft_storefront_schema,business_name,street_address,locality,region,postal_code,country_code,telephone",
      "prospect" => "target_host,check,observation",
      "competitors" => "business,query,market,map_position,review_count,active_ad"
    }.freeze

    attr_reader :maps_revision, :maps_keywords, :maps_request, :maps_grid
    attr_reader :ai_settings, :ai_samples, :ai_monitor_settings, :ai_schedule, :ai_cycle

    def initialize(site, owner:, workflow:)
      case workflow
      when "M1"
        @maps_revision = LocalFalcon::ScanCollection.revision(site) if owner
        @maps_keywords = site.keywords.order(priority: :desc, phrase: :asc).limit(100) if @maps_revision
        @maps_request = LocalFalcon::ScanCollection.scope(site).order(observed_on: :desc, id: :desc).first
        @maps_grid = LocalFalcon::GeogridExport.scope(site).order(observed_on: :desc, id: :desc).first
      when "M5"
        if owner
          @ai_settings = AiVisibilitySample.web_settings(site)
          @ai_monitor_settings = AiVisibilitySample.monitor_settings(site)
          @ai_schedule = site.ai_visibility_schedule
        end
        @ai_cycle = AiVisibilityCycle.scope(site).order(observed_on: :desc, id: :desc).first
        @ai_samples = site.source_snapshots.where(provider: AiVisibilitySample::PROVIDER)
          .where("metrics->>'host' = ?", site.host).order(created_at: :desc, id: :desc).limit(6)
      end
    end
  end
end
