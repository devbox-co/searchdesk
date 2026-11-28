require "digest"
require "uri"

module SeoWorkflows
  class AiVisibilitySample
    class Unavailable < StandardError; end
    class AlreadyReserved < Unavailable; end
    class BudgetExceeded < Unavailable; end

    PROVIDER = "DataForSEO AI responses"
    GOOGLE = "google_ai_overviews"
    DAILY_RESERVATION_MESSAGE = "This engine already has a sample or a reserved attempt for today (UTC)."
    CLAUDE = "claude"
    CLAUDE_COUNTRIES = %w[AR AT AU BE BR CA CH CL CN DE DK ES FI FR GB HK ID IN IT JP KR MX MY NL NO NZ PH PL PT RU SA SE TR TW US ZA].freeze
    CORE_ENGINES = [GOOGLE, "gemini", "perplexity", "chatgpt"].freeze
    MODELS = { GOOGLE => "Google Search", "gemini" => "gemini-2.5-flash", "perplexity" => "sonar", "chatgpt" => "gpt-4.1-mini", CLAUDE => "claude-haiku-4-5-20251001" }.freeze
    LABELS = { GOOGLE => "Google AI Overview", "gemini" => "Gemini", "perplexity" => "Perplexity", "chatgpt" => "ChatGPT", CLAUDE => "Claude" }.freeze

    def self.configured_for?(site)
      ENV["DATAFORSEO_AI_SITE_ID"] == site.id.to_s && ENV["DATAFORSEO_AI_SITE_HOST"] == site.host &&
        Tracking::DataForSeo.enabled?
    end

    def self.status_text(snapshot)
      metrics = snapshot.metrics
      case metrics["status"]
      when "queued"
        snapshot.created_at.utc.to_date == Time.current.utc.to_date ? "Queued for the worker." : "Queued sample expired."
      when "collecting"
        snapshot.updated_at > 5.minutes.ago ? "Awaiting the provider response." : "Provider response unconfirmed."
      when "cancelled" then "Cancelled because the approval or configuration changed."
      when "captured"
        if metrics["engine"] == GOOGLE
          return "No AI Overview was returned for this search." if metrics["overview_coverage"] == "no_overview"
          return "AI Overview content could not be confirmed for this search." if metrics["overview_coverage"] == "unavailable"
        end
        return "No usable citation URLs returned." if metrics["site_cited"].nil?

        "Site link observed: #{metrics['site_cited'] ? 'yes' : 'no'} across #{metrics.fetch('citation_count')} usable citation URLs."
      else
        "Provider response unconfirmed."
      end
    end

    def self.provider_settings(site)
      return unless configured_for?(site)

      country = ENV["DATAFORSEO_AI_WEB_COUNTRY"].to_s
      engines = ENV["DATAFORSEO_AI_WEB_ENGINES"].to_s.split(",").map(&:strip).uniq & MODELS.keys
      location = google_location(site, country)
      engines -= [GOOGLE] unless location
      engines -= [CLAUDE] unless CLAUDE_COUNTRIES.include?(country)
      return unless engines.any? && country.match?(/\A[A-Z]{2}\z/)

      { country: country, engines: engines, location: location }
    end

    def self.web_settings(site)
      settings = provider_settings(site)
      prompt = ENV["DATAFORSEO_AI_WEB_PROMPT"].to_s
      return unless settings && valid_input?(settings.fetch(:country), prompt)

      settings.except(:location).merge(prompt: prompt,
        revision: Digest::SHA256.hexdigest([settings.fetch(:country), prompt, settings.fetch(:location)].to_json))
    end

    def self.monitor_settings(site)
      settings = web_settings(site)
      return unless settings && (CORE_ENGINES - settings.fetch(:engines)).empty?
      return if premium_query?(settings.fetch(:prompt))

      scope = settings.fetch(:revision)
      revision = if settings.fetch(:engines).include?(CLAUDE)
        Digest::SHA256.hexdigest([scope, CLAUDE, MODELS.fetch(CLAUDE)].to_json)
      else
        scope
      end
      settings.merge(revision: revision, sample_revision: scope,
        google_market: google_location(site, settings.fetch(:country)).fetch("location"))
    end

    def self.measured?(snapshot)
      return false unless snapshot

      metrics = snapshot.metrics
      metrics["status"] == "captured" && [true, false].include?(metrics["site_cited"]) &&
        metrics["citation_count"].to_i.positive? &&
        (metrics["engine"] != GOOGLE || metrics["overview_coverage"] == "provider_payload")
    end

    def self.reserve_scheduled(schedule, cycle, engine, settings)
      reserve(site: schedule.site, owner_id: schedule.approved_by_id, engine: engine,
        country: settings.fetch(:country), prompt: settings.fetch(:prompt), status: "queued",
        attributes: { "cycle_id" => cycle.id, "schedule_revision" => schedule.approval_revision,
          "schedule_owner_id" => schedule.approved_by_id })
    end

    def self.request(site:, owner_id:, engine:, revision:)
      settings = web_settings(site)
      unless settings && settings.fetch(:engines).include?(engine) && settings.fetch(:revision) == revision
        raise Unavailable, "The sample configuration changed. Review the current prompt and try again."
      end

      snapshot = reserve(site:, owner_id:, engine:, country: settings.fetch(:country), prompt: settings.fetch(:prompt), status: "queued")
      enqueue!(snapshot, owner_id)
    end

    def self.enqueue!(snapshot, owner_id)
      raise ActiveJob::EnqueueError unless SeoAiVisibilitySampleJob.perform_later(snapshot.id, owner_id)
      snapshot
    rescue ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError
      snapshot.update!(metrics: snapshot.metrics.merge("status" => "unconfirmed"))
      raise Unavailable, "The sample could not be queued. The attempt remains reserved."
    end

    def self.perform(snapshot, owner_id)
      site = snapshot.site
      ready = site.with_lock do
        if snapshot.provider == ProspectAiVisibility::PROVIDER
          ProspectAiVisibility.claim(snapshot, owner_id)
        else
          claim(snapshot, owner_id)
        end
      end
      return unless ready

      capture(snapshot, engine: snapshot.metrics.fetch("engine"), country: ready.fetch(:country), prompt: ready.fetch(:prompt), aliases: ready[:brand_aliases])
    rescue Unavailable
      snapshot.update!(metrics: snapshot.metrics.merge("status" => "unconfirmed"))
    end

    def self.claim(snapshot, owner_id)
      site = snapshot.site
      snapshot.with_lock do
        metrics = snapshot.metrics
        next false unless snapshot.provider == PROVIDER && metrics["status"] == "queued"

        settings = web_settings(site)
        allowed = settings && metrics["host"] == site.host && site.workspace.memberships.exists?(user_id: owner_id, role: "owner") &&
          settings.fetch(:country) == metrics["country"] && settings.fetch(:engines).include?(metrics["engine"]) &&
          Digest::SHA256.hexdigest(settings.fetch(:prompt)) == metrics["prompt_digest"] &&
          MODELS[metrics["engine"]] == metrics["model"] && snapshot.created_at.utc.to_date == Time.current.utc.to_date &&
          (metrics["engine"] != GOOGLE || google_location(site, metrics["country"]) == metrics.slice("location_code", "location"))
        if allowed && metrics["cycle_id"]
          allowed = metrics["schedule_owner_id"] == owner_id &&
            AiVisibilitySchedule.approved?(site, owner_id, metrics["schedule_revision"], monitor_settings(site))
        end
        snapshot.update!(metrics: metrics.merge("status" => allowed ? "collecting" : "cancelled"))
        settings.merge(brand_aliases: Array(BrandMentions.aliases(site))) if allowed
      end
    end

    def self.call(site:, owner_id:, engine:, country:, prompt:)
      snapshot = reserve(site:, owner_id:, engine:, country:, prompt:, status: "unconfirmed")
      capture(snapshot, engine:, country:, prompt:, aliases: Array(BrandMentions.aliases(site)))
    end

    def self.reserved_for_day?(site, engine, day)
      site.source_snapshots.exists?(provider: [PROVIDER, ProspectAiVisibility::PROVIDER], external_id: "#{engine}-#{day}")
    end

    def self.reserve_prospect(site:, owner_id:, engine:, country:, prompt:, attributes:)
      reserve(site:, owner_id:, engine:, country:, prompt:, attributes:, status: "queued", provider: ProspectAiVisibility::PROVIDER)
    end

    def self.reserve(site:, owner_id:, engine:, country:, prompt:, status:, attributes: {}, provider: PROVIDER)
      unless configured_for?(site) && site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
        raise Unavailable, "Paid sampling requires a configured site and current workspace owner."
      end
      unless MODELS.key?(engine) && valid_input?(country, prompt) && (engine != CLAUDE || CLAUDE_COUNTRIES.include?(country))
        raise Unavailable, "Choose a supported engine and country and a public prompt of up to 488 characters."
      end

      location = {}
      if engine == GOOGLE
        location = google_location(site, country)
        raise Unavailable, "Verify the Google search market for the selected site and country first." unless location
        if premium_query?(prompt)
          raise Unavailable, "Use a public search question within the standard Google sample budget."
        end
      end

      now = Time.current
      external_id = "#{engine}-#{now.utc.to_date}"
      SourceSnapshot.transaction do
        Tracking::DataForSeoBudget.lock!
        if reserved_for_day?(site, engine, now.utc.to_date)
          raise AlreadyReserved, DAILY_RESERVATION_MESSAGE
        end
        if Tracking::DataForSeoBudget.daily_full?(now) || Tracking::DataForSeoBudget.rolling_full?(now)
          raise BudgetExceeded, "The configured DataForSEO task limit has been reached."
        end

        title = engine == GOOGLE ? "Google AI Overview search sample" : "#{LABELS.fetch(engine)} response sample"
        site.source_snapshots.create!(provider: provider, external_id: external_id, title: title,
          observed_on: now.in_time_zone(site.time_zone).to_date,
          scope: "One DataForSEO API response for the approved public prompt and country. Gemini receives the country as prompt context.",
          metrics: { "host" => site.host, "engine" => engine, "country" => country, "model" => MODELS.fetch(engine),
            "prompt_digest" => Digest::SHA256.hexdigest(prompt), "status" => status }.merge(location, attributes))
      end
    end

    def self.premium_query?(prompt)
      URI::DEFAULT_PARSER.unescape(prompt).scrub.match?(Tracking::DataForSeo::PREMIUM_OPERATOR)
    end

    def self.valid_input?(country, prompt)
      country.match?(/\A[A-Z]{2}\z/) && (1..488).cover?(prompt.length) &&
        prompt == prompt.strip && !prompt.match?(/[[:cntrl:]]/)
    end

    def self.google_location(site, country)
      return unless site.rank_location_verified_at && site.rank_country_code == country &&
        site.rank_location_code.to_i.positive? && site.rank_location_name.present?

      { "location_code" => site.rank_location_code, "location" => site.rank_location_name }
    end

    def self.capture(snapshot, engine:, country:, prompt:, aliases: nil)
      return capture_google(snapshot, prompt, aliases: aliases) if engine == GOOGLE

      model = MODELS.fetch(engine)
      reference, result = Tracking::DataForSeo.new.llm_response(engine: engine, model: model, country: country, prompt: prompt)
      sections = result.fetch("items").filter_map do |item|
        item["sections"] if item.is_a?(Hash) && item["type"] == "message" && item["sections"].is_a?(Array)
      end.flatten(1)
      unless sections.any? { |section| section.is_a?(Hash) && section["type"] == "text" }
        raise Unavailable, "The provider returned no text section. This attempt stays reserved."
      end
      citations = sections.grep(Hash).flat_map { |section| Array(section["annotations"]) }.grep(Hash).filter_map do |annotation|
        url = engine == "gemini" ? annotation["direct_url"] : annotation["url"]
        uri = URI.parse(url.to_s)
        uri.host.downcase.delete_suffix(".").delete_prefix("www.") if uri.is_a?(URI::HTTP) && uri.host && !uri.userinfo
      rescue URI::Error
        nil
      end
      host = snapshot.metrics.fetch("citation_host", snapshot.metrics.fetch("host")).delete_prefix("www.")
      mentions = {}
      if aliases
        answer_sections = result.fetch("items").grep(Hash).select { |item| item["type"] == "message" && item["role"].in?([nil, "assistant"]) }
          .flat_map { |item| Array(item["sections"]) }
        mentions["brand_mention"] = BrandMentions.score_llm(aliases: aliases, sections: answer_sections, result: result)
      end
      snapshot.update!(metrics: snapshot.metrics.merge(mentions).merge(
        "status" => "captured", "model" => result.fetch("model_name"), "provider_reference" => reference, "citation_count" => citations.size,
        "site_cited" => citations.empty? ? nil : citations.any? { |name| name == host || name.end_with?(".#{host}") }
      ))
      snapshot
    rescue Tracking::DataForSeo::Unavailable
      raise Unavailable, "The provider response could not be confirmed. This attempt stays reserved to avoid a duplicate charge."
    end

    def self.capture_google(snapshot, prompt, aliases:)
      metrics = snapshot.metrics
      reference, result = Tracking::DataForSeo.new.google_overview(keyword: prompt, location_code: metrics.fetch("location_code"))
      evidence = Tracking::GoogleAiOverview.sample(result, host: metrics.fetch("citation_host", metrics.fetch("host")))
      mentions = aliases ? { "brand_mention" => BrandMentions.score_google(aliases: aliases, result: result, coverage: evidence.fetch("coverage")) } : {}
      snapshot.update!(metrics: metrics.merge(mentions).merge("status" => "captured", "provider_reference" => reference,
        "overview_coverage" => evidence.fetch("coverage"), "citation_count" => evidence.fetch("citation_count", 0),
        "site_cited" => evidence["site_link_observed"], "device" => "desktop"))
      snapshot
    end

    private_class_method :claim, :reserve, :capture, :google_location, :capture_google
  end
end
