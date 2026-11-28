module SeoWorkflows
  module TrustpilotReviews
    KIND = "trustpilot_review_activity"
    LABEL = "Trustpilot weekly review activity"
    HEADERS = %w[profile_url week_ending new_reviews average_rating coverage].freeze
    PROFILE_HOSTS = %w[trustpilot.com www.trustpilot.com uk.trustpilot.com].freeze

    def self.profile_url(site)
      "https://www.trustpilot.com/review/#{site.host.delete_prefix('www.')}"
    end

    def self.summarize(site, rows, observed_on)
      unless rows.size <= 100 && rows.first.keys.sort == HEADERS.sort
        invalid!("Use only the five Trustpilot weekly columns shown in the import form, with up to 100 rows.")
      end

      profile = profile_url(site)
      records = rows.map do |row|
        verify_profile!(site, row.fetch("profile_url"))
        week = Date.iso8601(row.fetch("week_ending").to_s)
        invalid!("Use a Sunday before the observation date.") unless week.sunday? && week < observed_on
        coverage = row.fetch("coverage").to_s.strip.downcase
        invalid!("Set coverage to complete or partial.") unless coverage.in?(%w[complete partial])

        count = Integer(row.fetch("new_reviews").to_s, 10, exception: false)
        average = Float(row.fetch("average_rating").to_s, exception: false)
        unless count&.between?(0, 1_000_000) && (row["average_rating"].blank? || (count.positive? && average&.between?(1, 5)))
          invalid!("Enter a whole review count and an average of 1 to 5, or leave the average blank.")
        end

        { "week_ending" => week.iso8601, "new_reviews" => count, "average_rating" => average&.round(2),
          "complete_coverage" => coverage == "complete" }
      rescue Date::Error
        invalid!("Use YYYY-MM-DD for week_ending.")
      end
      invalid!("Use one row per week.") unless records.pluck("week_ending").uniq.size == records.size

      { "profile_url" => profile, "records" => records.sort_by { |row| row.fetch("week_ending") }.reverse }
    end

    def self.report_rows(site, day, now:)
      scope = site.source_snapshots.where(provider: EvidenceImport::PROVIDER, observed_on: ..now.in_time_zone(site.time_zone).to_date)
        .where("metrics->>'kind' = ? AND metrics->>'host' = ?", KIND, site.host)
        .order(observed_on: :desc, id: :desc)

      current_source, current = reading(scope, day)
      previous_source, previous = reading(scope, day - 7)
      anchor = current_source || previous_source || scope.first
      return [] unless anchor

      paths = Rails.application.routes.url_helpers
      message = if current
        count = current.fetch("new_reviews")
        coverage = current.fetch("complete_coverage") ? "Complete coverage." : "Partial coverage. Counts reflect the supplied sample."
        "Week ending #{day}: #{count} new #{'review'.pluralize(count)}. #{rating_text(current)} #{coverage}"
      else
        "Week ending #{day}: Coverage gap. No weekly Trustpilot row has been imported."
      end
      comparable = current&.fetch("complete_coverage") && previous&.fetch("complete_coverage")
      if comparable
        message += " Previous week: #{previous.fetch('new_reviews')} new #{'review'.pluralize(previous.fetch('new_reviews'))}. #{rating_text(previous)}"
      else
        message += " Two complete weeks are required for a comparison."
      end

      [{ "source" => "Trustpilot · Authorised review import", "text" => message, "path" => paths.source_snapshot_path(anchor),
        "baseline_path" => comparable && previous_source != anchor ? paths.source_snapshot_path(previous_source) : nil }.compact]
    end

    def self.reading(scope, day)
      date = day.iso8601
      source = scope.where("metrics->'records' @> CAST(? AS jsonb)", [{ "week_ending" => date }].to_json).first
      return [nil, nil] unless source

      [source, source.metrics.fetch("records").find { |record| record["week_ending"] == date }]
    end

    def self.rating_text(week)
      average = week["average_rating"]
      average ? "Average new-review rating #{average} out of 5." : "Average new-review rating unavailable."
    end

    def self.verify_profile!(site, value)
      url = Tracking::ResultUrl.parse(value.to_s.strip)
      profile_domain = url&.path&.match(%r{\A/review/([a-zA-Z0-9.-]+)/?\z})&.captures&.first
      unless url.is_a?(URI::HTTPS) && PROFILE_HOSTS.include?(url.host.downcase) && url.port == 443 &&
          !url.query && !url.fragment && profile_domain && Tracking::ResultUrl.host_matches?(site.host, profile_domain)
        invalid!("Every row must link to the public Trustpilot profile for the selected site’s exact website domain.")
      end
    end

    def self.invalid!(message)
      raise EvidenceImport::InvalidExport, message
    end

    private_class_method :reading, :rating_text, :verify_profile!, :invalid!
  end
end
