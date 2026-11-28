module SeoWorkflows
  class MonthlyPerformance
    include Rails.application.routes.url_helpers

    def initialize(site:, day:, now:)
      @site, @day, @now = site, day, now
      @closed = day == day.end_of_month && day < now.in_time_zone(site.time_zone).to_date
      @current = day.beginning_of_month..day
      previous_start = day.prev_month.beginning_of_month
      previous_end = @closed ? previous_start.end_of_month : [previous_start + (day.day - 1), previous_start.end_of_month].min
      @prior = previous_start..previous_end
    end

    def row(has_saved_evidence:)
      comparisons = PeriodComparisons.new(site: @site, current: @current, prior: @prior)
      organic = comparisons.organic_rankings
      maps = comparisons.maps_visibility
      reviews = review_comparison
      if !has_saved_evidence && organic.values_at("current_series", "previous_series").all?(&:zero?) &&
          maps.empty? && %w[current previous].all? { |period| reviews.fetch(period).fetch("covered_weeks").zero? }
        return
      end

      gaps = coverage_gaps(organic, maps, reviews)
      priorities = priorities(organic, maps, reviews)
      measures = [ranking_summary(organic), maps_summary(maps), review_summary(reviews)]
      report = {
        "start" => @current.begin.iso8601, "end" => @current.end.iso8601,
        "previous_start" => @prior.begin.iso8601, "previous_end" => @prior.end.iso8601,
        "closed_month" => @closed, "coverage" => gaps.empty? ? "complete" : "partial",
        "summary" => measures, "organic" => organic, "maps" => maps,
        "reviews" => reviews, "gaps" => gaps, "priorities" => priorities
      }
      text = [
        *measures,
        ("Coverage gaps. #{gaps.join(' ')}" if gaps.any?),
        "Next month’s priorities. #{priorities.map { |item| item.fetch('action') }.join(' ')}"
      ].compact.join(" ")
      { "source" => "Monthly performance summary", "text" => text, "monthly_performance" => report }
    end

    private

    def review_comparison
      ranges = { "current" => @current, "previous" => @prior }
      days = ranges.transform_values do |range|
        # Current-period previews include only weeks already closed for the site.
        WeeklyReviewEvidence.full_weeks(range).select { |date| Date.iso8601(date) < @now.in_time_zone(@site.time_zone).to_date }
      end
      feeds = WeeklyReviewEvidence.new(site: @site, start: @prior.begin, day: @day, now: @now).feeds
      shared = feeds.select { |feed| days.values.all? { |weeks| (weeks & feed.keys).any? } }.max_by do |feed|
        counts = days.values.map { |weeks| (weeks & feed.keys).size }
        [counts.min, counts.sum, counts.first]
      end
      result = days.to_h do |key, weeks|
        feed = shared || feeds.max_by { |candidate| (weeks & candidate.keys).size } || {}
        [key, review_period(weeks, feed)]
      end
      complete = shared.present? && result.values.all? { |period| period["complete"] }
      result.merge("comparable" => complete)
    end

    def review_period(weeks, feed)
      records = feed.values_at(*weeks).compact
      result = {
        "covered_weeks" => records.size, "expected_weeks" => weeks.size,
        "complete" => weeks.any? && records.size == weeks.size,
        "missing_weeks" => weeks - feed.keys,
        "sources" => records.pluck("snapshot_id").uniq.map { |id| source_snapshot_path(id) }
      }
      return result if records.empty?

      total = records.sum { |week| week.fetch("new_reviews") }
      rated = records.select { |week| week["average_rating"].is_a?(Numeric) }
      rating = if total.positive? && rated.sum { |week| week.fetch("new_reviews") } == total
        rated.sum { |week| week.fetch("average_rating") * week.fetch("new_reviews") }.fdiv(total).round(2)
      end
      unanswered = records.reverse.find { |week| week.fetch("unanswered_low_rating").positive? }
      result.merge("new_reviews" => total, "average_rating" => rating,
        "unanswered_source" => (source_snapshot_path(unanswered.fetch("snapshot_id")) if unanswered),
        "per_week" => total.fdiv(records.size).round(2),
        "unanswered" => records.sum { |week| week.fetch("unanswered_low_rating") }).compact
    end

    def coverage_gaps(organic, maps, reviews)
      gaps = []
      if organic["pairs"].zero?
        gaps << "Organic rankings have no comparable keyword and device readings across the two periods."
      elsif organic.fetch("pairs") < organic.fetch("tracked_series")
        gaps << "Only #{organic.fetch('pairs')} of #{organic.fetch('tracked_series')} tracked keyword and device pairs have usable readings in both periods."
      end
      if maps.empty?
        gaps << "A verified Maps grid with visibility measurements is missing for the current period."
      elsif !comparable_maps?(maps)
        gaps << "The current Maps grid has no prior grid with matching pins and a shared visibility measure."
      end
      unless reviews["comparable"]
        gaps << "Review trends need complete Monday–Sunday weeks from one feed in both periods."
      end
      if reviews.values_at("current", "previous").any? { |period| period.fetch("new_reviews", 0).positive? && period["average_rating"].nil? }
        gaps << "Some covered reviews lack rating evidence for a verified period average."
      end
      gaps
    end

    def ranking_summary(organic)
      text = if organic["pairs"].positive?
        counts = organic.fetch("counts")
        "Organic rankings across #{organic.fetch('pairs')} comparable keyword and device pairs. " \
          "#{counts.fetch('improved')} improved, #{counts.fetch('declined')} declined, #{counts.fetch('steady')} held steady, " \
          "and #{counts.fetch('outside')} stayed outside the tracked results."
      else
        "A change in organic rankings could not be measured."
      end
      @site.tracking_mode == "demo" ? "Simulated rankings. #{text}" : text
    end

    def maps_summary(maps)
      keyword = maps["keyword"]
      return "Maps visibility has no saved current grid." unless keyword
      before = maps.dig("previous", "share")
      after = maps.dig("current", "share")
      if before && after
        "Top-three Maps coverage for “#{keyword}” moved from #{before}% to #{after}% on the same grid."
      elsif comparable_maps?(maps)
        "Average Maps rank for “#{keyword}” moved from #{maps.dig('previous', 'average_rank')} to #{maps.dig('current', 'average_rank')} on the same grid."
      else
        "“#{keyword}” has a saved Maps grid awaiting a comparable reading."
      end
    end

    def comparable_maps?(maps)
      %w[share average_rank].any? { |field| maps.dig("current", field) && maps.dig("previous", field) }
    end

    def review_summary(reviews)
      before, after = reviews.values_at("previous", "current")
      if reviews["comparable"]
        "Google reviews averaged #{before.fetch('per_week')} per covered week in the prior period and #{after.fetch('per_week')} in the current period."
      else
        "Google review evidence covers #{before.fetch('covered_weeks')} of #{before.fetch('expected_weeks')} prior weeks " \
          "and #{after.fetch('covered_weeks')} of #{after.fetch('expected_weeks')} current weeks."
      end
    end

    def priorities(organic, maps, reviews)
      ranking = organic.fetch("changes").find { |change| change["direction"] == "declined" }
      ranking_priority = if ranking
        [1, "Check which page ranks for “#{ranking.fetch('term')}” on #{ranking.fetch('device')} and confirm it’s the intended page.",
          "Compare the next saved position on the same device and in the same market.", ranking.fetch("source_path")]
      else
        [4, "Keep the same organic keywords, markets and devices in next month’s tracking.",
          "Save a comparable reading for each keyword and device.", rankings_path(source: "local", day: @day)]
      end
      maps_priority = if maps["current"]
        fell = maps.dig("current", "share") && maps.dig("previous", "share") && maps.dig("current", "share") < maps.dig("previous", "share")
        instruction = fell ? "Inspect the areas where Maps top-three visibility declined" : "Repeat the Google Maps scan"
        [fell ? 2 : 3, "#{instruction} for “#{maps.fetch('keyword')}”.",
          "Compare top-three coverage and average rank on the same pins.", maps.fetch("current").fetch("source_path")]
      else
        [3, "Save a verified Maps grid for a priority search term.",
          "Record the keyword and grid pins for next month’s comparison.", local_falcon_connection_path(anchor: "maps-scans")]
      end
      current = reviews.fetch("current")
      review_priority = if current.fetch("unanswered", 0).positive?
        [0, "Check the unanswered low-rated Google reviews and prepare replies for approval.",
          "Review the unanswered count in the next M2 report.", current.fetch("unanswered_source")]
      else
        [reviews["comparable"] ? 5 : 3, "Keep complete weekly Google review records for next month.",
          "Track new reviews per complete week from the same feed.", setup_seo_workflows_path(anchor: "M2")]
      end
      [ranking_priority, maps_priority, review_priority].sort_by(&:first).map do |_, action, measure, path|
        { "action" => action, "measure" => measure, "source_path" => path }
      end
    end
  end
end
