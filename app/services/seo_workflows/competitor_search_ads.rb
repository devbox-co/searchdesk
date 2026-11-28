module SeoWorkflows
  module CompetitorSearchAds
    class InvalidTarget < StandardError; end

    def self.targets(site)
      saved = site.p2_search_ads_target
      return [] unless saved["site_host"] == site.host

      saved.fetch("targets") { [saved.except("site_host")] }
    end

    def self.save_target!(site, owner, capture_id: nil, cid: nil, domain:, name: nil, site_id: nil)
      host = Tracking::GoogleSearchAds.host(domain)
      site.with_lock do
        unless host && host != Tracking::GoogleSearchAds.host(site.host) &&
            site.workspace.memberships.exists?(user_id: owner.id, role: "owner")
          raise InvalidTarget, "Enter the competitor’s public website domain."
        end

        if capture_id.present?
          capture = CompetitorPacks.scope(site).find(capture_id)
          listing = capture.evidence.fetch(Tracking::GoogleLocalPack::KEY).fetch("listings").find { |item| item["cid"] == cid }
          raise InvalidTarget, "Choose a saved competitor listing." unless listing
          name = listing.fetch("name")
        elsif site.id.to_s != site_id || !name.is_a?(String) || !name.strip.length.between?(2, 120) || name.match?(/[<>[:cntrl:]]/)
          raise InvalidTarget, "Enter a public competitor name for the selected site."
        end

        watch = targets(site).reject { |target| target["host"] == host || (cid && target["cid"] == cid) }
        raise InvalidTarget, "The competitor list already has ten websites." if watch.size >= 10

        watch << { "capture_id" => capture&.id, "cid" => cid, "name" => name.strip, "host" => host }.compact
        site.update!(p2_search_ads_target: { "site_host" => site.host, "targets" => watch })
      end
    end

    def self.captures(site, range)
      RankObservation.provider_for(site).merge(TrackingSeries.current)
        .where(daily_slots: { day: range }).order("daily_slots.day DESC", id: :desc)
        .includes(daily_slot: { tracking_series: :keyword })
    end

    def self.matches(capture, target)
      sample(capture).fetch("ads", []).select { |row| row["host"] == target["host"] }
    end

    def self.sample(capture)
      capture.evidence.fetch(Tracking::GoogleSearchAds::KEY, {})
    end

    def self.status(capture, target)
      return :observed if matches(capture, target).any?
      return :not_observed if sample(capture)["coverage"] == "complete"

      :gap
    end

    def self.status_text(capture, target)
      case status(capture, target)
      when :observed
        positions = matches(capture, target).pluck("position").uniq.join(", ")
        note = sample(capture)["coverage"] == "partial" ? " Some ad rows could not be verified." : ""
        "Observed at result position #{positions}.#{note}"
      when :not_observed then "No matching Search ad in this capture."
      else "Coverage gap. #{sample(capture).empty? ? 'No saved Search ad data.' : 'Search ad coverage is incomplete.'}"
      end
    end

    def self.report_rows(site, range)
      competitors = targets(site)
      return [] if competitors.empty?

      routes = Rails.application.routes.url_helpers
      records = captures(site, range).limit(500).to_a
      if records.empty?
        return [{ "source" => "DataForSEO · Competitor Google Search ads",
          "text" => "Coverage gap. No saved ranking captures for #{competitors.pluck('name').join(', ')} in this period.",
          "path" => routes.competitor_ads_seo_workflows_path }]
      end

      records.group_by { |capture| capture.tracking_series.id }.values.first(20).flat_map do |series_captures|
        series = series_captures.first.tracking_series
        competitors.map do |competitor|
          by_status = series_captures.group_by { |capture| status(capture, competitor) }
          counts = %i[observed not_observed gap].map { |key| by_status.fetch(key, []).size }
          evidence = by_status[:observed]&.first || series_captures.first
          { "source" => "DataForSEO · Competitor Google Search ads",
            "text" => "#{competitor['name']} (#{competitor['host']}) · #{series.keyword.phrase} · #{series.settings['location']} · #{series.device}. " \
              "Saved page-one samples: #{counts[0]} observed, #{counts[1]} no matching Search ad, #{counts[2]} coverage gaps.",
            "path" => routes.competitor_ad_capture_seo_workflows_path(capture_id: evidence.id) }
        end
      end
    end
  end
end
