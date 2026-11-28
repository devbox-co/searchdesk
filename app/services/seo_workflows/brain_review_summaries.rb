module SeoWorkflows
  class BrainReviewSummaries
    include Rails.application.routes.url_helpers

    GOOGLE_PROVIDERS = [LocalSeoData::DataForSeoCollection::PROVIDER, LocalSeoData::Collection::PROVIDER].freeze
    MAX_RECEIPTS = 100

    def initialize(site, as_of:)
      @site = site
      @end = as_of.prev_week(:sunday)
      @dates = (0..4).map { |offset| (@end - offset.weeks).iso8601 }
      @receipts = site.source_snapshots.where(observed_on: (@end - 4.weeks)..as_of)
        .where("metrics->>'host' = ? AND jsonb_typeof(metrics->'records') = 'array'", site.host)
        .order(observed_on: :desc, id: :desc)
    end

    def build
      google = GOOGLE_PROVIDERS.filter_map { |provider| google_feed(provider) }
      imported_google = @receipts.where(provider: EvidenceImport::PROVIDER)
        .where("metrics->>'kind' = 'review_activity'").limit(MAX_RECEIPTS)
        .lazy.map { |receipt| weeks(receipt, imported_google: true) }.find(&:present?)
      google << feed("Authorised weekly Google import", imported_google) if imported_google

      trustpilot = trustpilot_feed
      return if google.empty? && trustpilot.empty?

      {
        "week_ending" => @end.iso8601,
        "google" => google.presence || [feed("Google", {})],
        "trustpilot" => [feed("Authorised Trustpilot import", trustpilot)]
      }
    end

    private

    def google_feed(provider)
      candidates = @receipts.where(provider: provider)
        .where("metrics->>'kind' = 'review_activity' AND metrics->>'state' = 'captured'")
        .where("NULLIF(metrics->>'scope_digest', '') IS NOT NULL AND metrics->>'sandbox' IS DISTINCT FROM 'true'")
        .where("metrics->>'period_on' BETWEEN ? AND ?", @dates.last, @dates.first)
        .limit(MAX_RECEIPTS).filter_map do |receipt|
          readings = weeks(receipt)
          [receipt.metrics.fetch("scope_digest"), readings] if readings.present?
        end
      return if candidates.empty?

      scope = candidates.first.first
      selected = candidates.each_with_object({}) do |(receipt_scope, readings), merged|
        next unless receipt_scope == scope

        readings.each do |date, reading|
          previous = merged[date]
          if previous.nil? || (previous.fetch("coverage") == "partial" && reading.fetch("coverage") == "complete")
            merged[date] = reading
          end
        end
      end
      feed(provider, selected)
    end

    def trustpilot_feed
      @receipts.where(provider: EvidenceImport::PROVIDER)
        .where("metrics->>'kind' = ? AND metrics->>'profile_url' = ?", TrustpilotReviews::KIND,
          TrustpilotReviews.profile_url(@site)).limit(MAX_RECEIPTS).each_with_object({}) do |receipt, merged|
        weeks(receipt).each { |date, reading| merged[date] ||= reading }
      end
    end

    def weeks(receipt, imported_google: false)
      receipt.metrics.fetch("records").each_with_object({}) do |record, result|
        next unless record.is_a?(Hash)

        date, count, average, complete = record.values_at("week_ending", "new_reviews", "average_rating", "complete_coverage")
        next unless @dates.include?(date) && date < receipt.observed_on.iso8601 &&
          count.is_a?(Integer) && count.between?(0, 1_000_000)

        # Authorised Google weekly imports declare complete Mondays through Sundays.
        complete = true if imported_google && complete.nil?
        average = nil unless count.positive? && average.is_a?(Numeric) && average.between?(1, 5)
        result[date] = { "week_ending" => date, "new_reviews" => count, "average_rating" => average,
          "coverage" => complete == true ? "complete" : "partial", "source_path" => source_snapshot_path(receipt) }
      end
    end

    def feed(label, readings)
      rows = @dates.map { |date| readings.fetch(date) { { "week_ending" => date, "coverage" => "missing" } } }
      { "label" => label, "weeks" => rows }
    end
  end
end
