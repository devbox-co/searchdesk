module Tracking
  module GoogleSearchAds
    KEY = "google_search_ads_v1"
    RECEIPT_KEY = "search_ads_receipt"
    MAX_ROWS = 30

    def self.read(items, receipt)
      return unless items.is_a?(Array) && items.size.between?(1, 500) && items.all?(Hash)

      paid = items.select { |item| item["type"] == "paid" }
      page_one = paid.select { |item| item["page"] == 1 }
      rows = page_one.filter_map do |item|
        host = advertiser_host(item)
        [host, item["rank_absolute"]] if host && item["rank_absolute"].is_a?(Integer) && item["rank_absolute"].positive?
      end.sort_by(&:last)
      complete = complete_page?(items, receipt, paid) && rows.size == page_one.size && rows.size <= MAX_ROWS
      return unless receipt || rows.any?

      { "coverage" => complete ? "complete" : "partial", "paid_rows" => page_one.size,
        "ads" => rows.first(MAX_ROWS).map { |host, position| { "host" => host, "position" => position } } }
    end

    def self.host(value)
      normalized = value.to_s.strip.downcase.delete_suffix(".").delete_prefix("www.")
      normalized if Site::HOST_FORMAT.match?(normalized)
    end

    def self.advertiser_host(item)
      displayed = host(item["domain"])
      destination = ResultUrl.parse(item["url"]) if item["url"].is_a?(String)
      direct = host(destination&.host)
      if destination && (direct&.match?(/\A(?:[a-z0-9-]+\.)*(?:googleadservices\.com|doubleclick\.net)\z/) ||
          (direct&.match?(/\Agoogle\.(?:com|[a-z]{2}|co\.[a-z]{2})\z/) && destination.path == "/aclk"))
        return displayed
      end

      return if item["url"].present? && !destination
      return if displayed && direct && displayed != direct

      displayed || direct
    end

    def self.complete_page?(items, receipt, paid)
      return false unless receipt.is_a?(Hash) && receipt["pages_count"].is_a?(Integer) && receipt["pages_count"].positive? &&
        receipt["items_count"] == items.size && receipt["item_types"].is_a?(Array) && receipt["item_types"].include?("organic") &&
        receipt["item_types"].include?("paid") == paid.any?

      paid.all? { |item| item["page"].is_a?(Integer) && item["page"].between?(1, receipt["pages_count"]) } &&
        items.any? { |item| item["type"] == "organic" && item["page"] == 1 }
    end

    private_class_method :advertiser_host, :complete_page?
  end
end
