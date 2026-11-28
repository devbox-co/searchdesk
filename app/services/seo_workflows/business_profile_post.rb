require "uri"

module SeoWorkflows
  module BusinessProfilePost
    class Invalid < StandardError; end

    ACTIONS = {
      "LEARN_MORE" => "Learn more", "BOOK" => "Book", "ORDER" => "Order",
      "SHOP" => "Shop", "SIGN_UP" => "Sign up"
    }.freeze
    MAX_PHOTOS = 3
    MAX_URL_LENGTH = 2_048

    def self.details(photo_urls:, action_type:, action_url:)
      unless [photo_urls, action_type, action_url].all? { |value| value.nil? || value.is_a?(String) }
        raise Invalid, "Enter the photo and button fields as text."
      end

      urls = photo_urls.to_s.lines.map(&:strip).reject(&:empty?)
      unless urls.size <= MAX_PHOTOS && urls.uniq == urls && urls.all? { |url| public_https?(url, photo: true) }
        raise Invalid, "Enter up to #{MAX_PHOTOS} distinct public HTTPS photo URLs, one per line."
      end

      type = action_type.to_s.strip
      url = action_url.to_s.strip
      result = {}
      result["photo_urls"] = urls if urls.any?
      return result if type.blank? && url.blank?

      unless ACTIONS.key?(type) && public_https?(url)
        raise Invalid, "Choose a button and enter its public HTTPS destination, or leave both fields blank."
      end

      result.merge("call_to_action" => { "type" => type, "url" => url })
    end

    def self.photo_origins(rows)
      rows.flat_map { |row| Array(row["photo_urls"]) }.uniq.filter_map do |url|
        "https://#{URI.parse(url).host.downcase}" if public_https?(url, photo: true)
      end.uniq
    end

    def self.public_https?(url, photo: false)
      return false unless url.is_a?(String) && url.bytesize <= MAX_URL_LENGTH && !url.match?(/[[:space:]\\[:cntrl:]]/)

      uri = URI.parse(url)
      host = uri.host.to_s.downcase
      uri.is_a?(URI::HTTPS) && uri.userinfo.nil? && uri.port == 443 && Site::HOST_FORMAT.match?(host) &&
        !host.end_with?(".local", ".internal", ".localhost", ".lan", ".home", ".corp") &&
        (!photo || (uri.path.present? && uri.path != "/" && uri.fragment.nil?))
    rescue URI::Error
      false
    end
    private_class_method :public_https?
  end
end
