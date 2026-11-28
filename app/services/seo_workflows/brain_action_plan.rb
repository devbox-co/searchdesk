module SeoWorkflows
  class BrainActionPlan
    include Rails.application.routes.url_helpers

    # Draft links point to Searchdesk pages with their own workspace access checks.
    EVIDENCE_PATH = %r{\A/(?:source_snapshots|keywords|seo_workflows)/[1-9]\d*(?:\?device=(?:desktop|mobile))?\z}

    def initialize(bundle, as_of:)
      @as_of = as_of
      entries = bundle.fetch("reports").select { |report| report["period_on"] <= as_of.iso8601 }
      @entry = entries.find do |report|
        report["weekly_performance"].present? ||
          (%w[approved delivered].include?(report["status"]) && report["monthly_performance"].present?)
      end
      @weekly = @entry&.key?("weekly_performance")
      @report = @entry&.fetch(@weekly ? "weekly_performance" : "monthly_performance") || {}
      @grid = bundle.fetch("maps_grids").find { |grid| grid["observed_on"] <= as_of.iso8601 }
    end

    def build
      checks = [organic, maps, reviews]
      ordered = checks.sort_by { |check| [check.fetch("priority"), check.fetch("area")] }
      {
        "as_of" => @as_of.iso8601, "report_period" => @entry&.fetch("period_on"),
        "report" => (link(@entry["report_path"], "Open saved #{@entry['template']} report") if @entry),
        "checks" => checks, "roadmap" => ordered, "next_action" => ordered.first
      }
    end

    private

    def organic
      rankings = @report.fetch("organic", {})
      pairs = rankings.fetch("pairs", 0)
      scope = rankings.fetch("tracked_series", pairs)
      counts = rankings.fetch("counts", {})
      sample = rankings.fetch("changes", []).find { |row| row["direction"] == "declined" }
      simulated = @report["status"].to_s.start_with?("Simulated data.") ||
        Array(@report["summary"]).any? { |line| line.start_with?("Simulated rankings.") }
      gap = if simulated
        "These organic rankings are simulated. Comparable live readings are needed."
      elsif pairs.zero?
        "No comparable organic keyword and device readings were saved for both periods."
      elsif pairs < scope
        "#{scope - pairs} tracked keyword and device pairs lack comparable readings."
      end
      finding = if pairs.positive?
        "#{pairs} comparable keyword and device pairs. #{counts.fetch('improved', 0)} improved, " \
          "#{counts.fetch('declined', 0)} declined, #{counts.fetch('steady', 0)} held steady, " \
          "and #{counts.fetch('outside', 0)} stayed outside the tracked results."
      end
      attention = !simulated && counts.fetch("declined", 0).positive?
      action = if attention && sample
        "Check which page ranks for “#{sample.fetch('term')}” on #{sample.fetch('device')}."
      elsif attention
        "Open the saved rankings comparison and review the searches that declined."
      elsif gap
        "Save comparable organic readings for the same keywords, markets and devices."
      else
        "Repeat the same organic ranking checks in the next reporting period."
      end
      check("Organic rankings", finding, gap, action, priority: attention ? 1 : gap ? 3 : 6,
        links: [link(sample&.fetch("source_path", nil), "Open ranking history"),
                report_link, { "label" => "Open rankings", "path" => rankings_path }])
    end

    def maps
      readings = @report.fetch("maps", {})
      current, previous = readings.values_at("current", "previous")
      metric, label, unit = if current&.fetch("share", nil) && previous&.fetch("share", nil)
        ["share", "Top-three visibility across the grid", "%"]
      elsif current&.fetch("average_rank", nil) && previous&.fetch("average_rank", nil)
        ["average_rank", "Average Maps rank", ""]
      end
      links = [dated_source(current, "Current grid"), dated_source(previous, "Previous grid")].compact
      if metric
        before, after = previous.fetch(metric), current.fetch(metric)
        declined = metric == "share" ? after < before : after > before
        finding = "#{label} for “#{readings.fetch('keyword')}” moved from #{before}#{unit} to #{after}#{unit} on matching grids."
        action = declined ? "Inspect the grid pins where Maps visibility fell." : "Repeat the Maps scan with the same search and pins."
        return check("Maps visibility", finding, nil, action, priority: declined ? 2 : 6, links: links + [report_link])
      end

      has_grid = current.present? || @grid.present?
      if current.blank? && @grid
        links << dated_source(@grid.merge("date" => @grid.fetch("observed_on")), "Saved baseline grid")
      end
      finding = "A verified grid is available for “#{readings['keyword'] || @grid&.fetch('keyword')}”." if has_grid
      gap = has_grid ? "A second matching grid with a shared visibility measure is missing." : "No verified Maps grid was found."
      action = has_grid ? "Save a second Maps grid using the same search and pins." : "Save a verified Maps baseline for a priority search."
      check("Maps visibility", finding, gap, action, priority: 4,
        links: links + [{ "label" => "Open Maps scan setup", "path" => local_falcon_connection_path(anchor: "maps-scans") }])
    end

    def reviews
      readings = @report.fetch("reviews", {})
      current, previous = readings.values_at("current", "previous")
      count = current&.fetch("new_reviews", nil)
      prior_count = previous&.fetch("new_reviews", nil)
      comparable = @weekly ? !count.nil? && !prior_count.nil? : readings["comparable"] == true
      unanswered = current&.fetch(@weekly ? "unanswered_low_rating" : "unanswered", 0).to_i
      finding = if comparable && @weekly
        "#{count} new Google reviews in the saved week, compared with #{prior_count} the previous week."
      elsif comparable
        "#{current.fetch('per_week')} new Google reviews per covered week, compared with #{previous.fetch('per_week')} in the prior period."
      elsif count
        "#{count} new Google reviews in the available current-period evidence."
      end
      if unanswered.positive?
        review_label = unanswered == 1 ? "review" : "reviews"
        finding = [finding, "#{unanswered} unanswered low-rated Google #{review_label}."].compact.join(" ")
      end
      gap = "Comparable review trends require complete periods from the same Google review source." unless comparable
      new_one_star = @weekly && current&.fetch("new_one_star", 0).to_i.positive?
      before, after = @weekly ? [prior_count, count] : [previous&.fetch("per_week", nil), current&.fetch("per_week", nil)]
      fell = comparable && before&.positive? && after < before * 0.6
      priority = 6
      action = if unanswered.positive?
        priority = 0
        "Check the unanswered low-rated Google reviews and prepare replies for owner approval."
      elsif new_one_star
        priority = 0
        finding = [finding, "A new one-star Google review was observed."].compact.join(" ")
        "Read the new one-star Google review and check whether it needs follow-up."
      elsif fell
        priority = 2
        "Check whether recent review requests reached customers."
      elsif comparable
        "Keep saving complete weeks of Google review activity from the same source."
      else
        priority = 5
        "Save complete weeks of Google review activity from the same source to establish a comparison."
      end
      links = if @weekly
        [dated_source(current, "Current reviews"), dated_source(previous, "Previous reviews")]
      else
        [link(current&.fetch("unanswered_source", nil), "Open unanswered review evidence"), report_link]
      end
      check("Google reviews", finding, gap, action, priority: priority,
        links: links + [{ "label" => "Open review setup", "path" => setup_seo_workflows_path(anchor: "M2") }])
    end

    def check(area, finding, gap, action, priority:, links:)
      { "area" => area, "finding" => finding, "gap" => gap, "action" => action, "priority" => priority,
        "attention" => priority <= 2, "links" => links.compact.uniq { |entry| entry.fetch("path") } }
    end

    def report_link
      link(@entry&.fetch("report_path", nil), "Open saved comparison")
    end

    def dated_source(reading, label)
      return unless reading

      link(reading["source_path"], [label, reading["date"]].compact.join(" · "))
    end

    def link(path, label)
      return unless EVIDENCE_PATH.match?(path.to_s)

      { "label" => label, "path" => path }
    end
  end
end
