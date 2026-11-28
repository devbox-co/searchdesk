module SiteAudits
  class PageSignals
    include PublicPageReader

    def initialize(uri, fetcher: Fetcher.new, sleeper: ->(seconds) { sleep(seconds) }, renderer: RenderedPage.new)
      @uri, @fetcher, @sleeper, @renderer = uri, fetcher, sleeper, renderer
      @scope = PublicUrl.new(uri.host, https_only: true)
    end

    def call
      result = { "url" => @uri.to_s, "status" => "unavailable" }
      start_requests(request_limit: 16, time_limit: 54)
      page = read_public_page(@uri, "comparison")
      result["url"] = page.uri.to_s
      static = inspect_page(page)
      result.merge!(static.except(:values))
      result["render"] = compare_render(page, static)
      result
    rescue Stop, Fetcher::Error => error
      failure(result, error.message)
    rescue URI::Error, Nokogiri::XML::SyntaxError, EncodingError
      failure(result, "The public page returned markup that could not be read.")
    end

    private

    def inspect_page(page)
      values = {}
      document = readable_html(page, "comparison", require_content: false) do |raw_document|
        values["storefront_markup"] = LocalBusinessMarkup.extract(raw_document, page.uri.to_s, @uri.host)
      end
      metadata = ListingPage.metadata(document)
      values.merge!(metadata.slice("title", "description", "h1"))
      result = { "status" => "observed", "fields" => metadata.fetch("field_states"), "storefront_markup" => values["storefront_markup"].present? }
      main = document.css("main, [role='main']")
      if main.one?
        main.first.css("nav, footer, aside, form, [role='navigation']").remove
        headings = main.first.css("h2, h3").map { |heading| heading.text.squish }.reject(&:empty?)
        words = main.first.xpath(".//text()").flat_map { |text| text.content.scan(/[[:alnum:]]+/) }
        result.merge!("main_headings" => headings.size, "main_words" => words.size)
        values.merge!("main_headings" => headings, "main_words" => words)
      end
      unless readable_content?(document)
        result.merge!("status" => "unavailable", "reason" => "The comparison page supplied no readable content.")
      end
      result.merge(values: values)
    end

    def compare_render(page, static)
      outcome = @renderer.capture(page) { |address, kind| render_asset(page.uri, address, kind) }
      issues = Array(outcome["issues"]) & RenderedPage::ISSUES.keys
      return { "status" => "incomplete", "issues" => issues.presence || ["capture_unavailable"] } unless outcome["html"].is_a?(String)

      rendered_page = Page.new(page.uri, page.visited, Fetcher::Response.new(200, nil, "text/html", "", outcome["html"]))
      rendered = inspect_page(rendered_page)
      issues << "unreadable_document" if rendered["status"] == "unavailable"
      changes = %w[title description h1 main_words main_headings storefront_markup].select do |field|
        before = static[:values][field]
        after = rendered[:values][field]
        before != after || static.fetch("fields")[field] != rendered.fetch("fields")[field]
      end
      { "status" => issues.empty? ? "complete" : "incomplete", "issues" => issues,
        "signals" => rendered.except(:values), "changed_fields" => changes }
    rescue Stop, Nokogiri::XML::SyntaxError, EncodingError
      { "status" => "incomplete", "issues" => ["unreadable_document"] }
    end

    def render_asset(base, address, kind)
      return unless Fetcher::ASSET_TYPES.key?(kind)
      uri = @scope.resolve(address, base: base, asset: true)
      return unless uri && uri.host == base.host && policy_for(uri).allowed?(uri.request_uri)

      types = Fetcher::ASSET_TYPES.fetch(kind)
      response = fetch(uri, asset: types)
      response if response.status == 200 && types.include?(response.content_type) && response.body.present?
    rescue Stop, Fetcher::Error
      nil
    end

    def failure(result, message)
      result.merge("reason" => message, "render" => { "status" => "incomplete", "issues" => ["unreadable_document"] })
    end
  end
end
