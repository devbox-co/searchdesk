module SiteAudits
  class ProspectDirectoryReader
    include PublicPageReader

    def initialize(url)
      @scope = PublicUrl.new(url.host, https_only: true)
      @uri = @scope.resolve(url.to_s, base: url)
      @fetcher = Fetcher.new
      @sleeper = ->(seconds) { sleep(seconds) }
    end

    def call
      return unless @uri

      start_requests(request_limit: 4, time_limit: 30)
      page = read_public_page(@uri, "directory")
      rows = []
      readable_html(page, "directory", require_content: false) do |document|
        rows = LocalBusinessMarkup.business_nodes(document).filter_map do |node|
          address = node["address"]
          if address.is_a?(Hash)
            address = address.values_at("streetAddress", "addressLocality", "addressRegion", "postalCode")
              .grep(String).join(" ")
          end
          { "name" => node["name"], "address" => address, "phone" => node["telephone"] }
        end
      end
      { "page" => page.uri.to_s.delete_suffix("/"), "records" => rows.uniq }
    rescue CrawlRequests::Stop, Fetcher::Error, URI::Error, Nokogiri::XML::SyntaxError, EncodingError
      nil
    end
  end
end
