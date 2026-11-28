module SeoWorkflows
  class PeriodComparisons
    include Rails.application.routes.url_helpers

    def initialize(site:, current:, prior:)
      @site, @current, @prior = site, current, prior
    end

    def organic_rankings
      source = @site.tracking_mode
      observations = RankObservation.joins(daily_slot: { tracking_series: :keyword }).merge(TrackingSeries.current)
        .where(keywords: { site_id: @site.id }, tracking_series: { source: source }, rank_observations: { source: source },
          daily_slots: { day: @prior.begin..@current.end }).where("tracking_series.settings->>'host' = ?", @site.host)
        .comparable.where("rank_observations.status = 'outside' OR rank_observations.position > 0")
        .order("daily_slots.day DESC", "rank_observations.id DESC")
        .pluck("tracking_series.id", "keywords.id", "keywords.phrase", "tracking_series.device",
          "daily_slots.day", "rank_observations.position", "rank_observations.status", "tracking_series.settings")
        .group_by(&:first)
      current_count = 0
      prior_count = observations.count { |_, series| series.any? { |record| @prior.cover?(record[4]) } }
      changes = observations.values.filter_map do |series|
        current = series.find { |record| @current.cover?(record[4]) }
        next unless current

        current_count += 1
        previous = series.find { |record| @prior.cover?(record[4]) }
        next unless previous

        _, keyword_id, term, device, date, position, state, settings = current
        old_state, old_position = previous.values_at(6, 5)
        direction = if state == "outside"
          old_state == "outside" ? "outside" : "declined"
        elsif old_state == "outside" || position < old_position
          "improved"
        elsif position > old_position
          "declined"
        else
          "steady"
        end
        { "term" => term, "device" => device, "direction" => direction, "market" => settings["location"],
          "current" => { "date" => date.iso8601, "position" => position, "status" => state },
          "previous" => { "date" => previous[4].iso8601, "position" => old_position, "status" => old_state },
          "source_path" => keyword_path(keyword_id, device: device) }
      end
      counts = %w[improved declined steady outside].index_with { |direction| changes.count { |item| item.fetch("direction") == direction } }
      biggest_decline = changes.select { |item| item["direction"] == "declined" }.max_by do |item|
        current, previous = item.values_at("current", "previous")
        [current["status"] == "outside" ? 1 : 0, current["position"].to_i - previous["position"].to_i]
      end
      displayed = ([biggest_decline].compact + changes.reject { |item| item["direction"] == "outside" }).uniq.first(8)
      tracked = TrackingSeries.current.joins(:keyword).where(keywords: { site_id: @site.id }, source: source)
        .where("tracking_series.settings->>'host' = ?", @site.host).count
      { "pairs" => changes.size, "current_series" => current_count, "previous_series" => prior_count,
        "tracked_series" => tracked, "counts" => counts, "changes" => displayed }
    end

    def maps_visibility
      scans = LocalFalcon::MapsSummary.verified_scan_scope(@site).order(observed_on: :desc, id: :desc)
      current = scans.where(observed_on: @current).limit(30).find do |scan|
        summary = LocalFalcon::MapsSummary.new(scan)
        summary.share || summary.average_rank
      end
      return {} unless current

      grid = LocalFalcon::ScanGrid.new(current)
      prior = scans.where(observed_on: @prior).where("LOWER(keyword) = ?", current.keyword.downcase)
        .where.not(map_grid: nil).limit(30).find { |scan| grid.matches?(LocalFalcon::ScanGrid.new(scan)) }
      result = { "keyword" => current.keyword, "current" => scan_reading(current) }
      result["previous"] = scan_reading(prior) if prior
      result
    end

    private

    def scan_reading(snapshot)
      reading = LocalFalcon::MapsSummary.new(snapshot)
      { "date" => snapshot.observed_on.iso8601, "share" => reading.share, "average_rank" => reading.average_rank,
        "source_path" => source_snapshot_path(snapshot) }
    end

  end
end
