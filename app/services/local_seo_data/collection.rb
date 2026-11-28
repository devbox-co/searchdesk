module LocalSeoData
  class Collection
    PROVIDER = "Local SEO Data"
    KINDS = { "M2" => "review_activity", "M3" => "gbp_monitor", "M4" => "dedicated_lsa", "E3" => "citation_audit" }.freeze
    Approval = Data.define(:provider, :scope, :cost, :revision)

    def self.approval_details(site, task)
      return unless enabled?(site, task)

      data_for_seo = data_for_seo?(site, task)
      provider = data_for_seo ? DataForSeoCollection::PROVIDER : PROVIDER
      input = data_for_seo ? DataForSeoCollection.settings(task) : settings(site, task)
      scope = case task
      when "M2", "M3" then "Google Place ID #{input.fetch(:place_id)} · #{input[:location] || "market code #{input.fetch(:location_code)}"}"
      when "M4" then "#{input.fetch(:keyword)} · #{input.fetch(:location)}"
      when "E3" then "Up to 15 directory checks for #{site.host}"
      end
      cost = if data_for_seo
        task == "M2" ? "One billable review request for up to 100 reviews, billed per results page." : "One billable Business Profile lookup."
      else
        { "M2" => "One billable review request for up to 100 reviews.",
          "M3" => "Five credits for one Business Profile reading.",
          "M4" => "Two credits for one Local Services Ads sample.",
          "E3" => "One billable directory audit at the provider’s configured rate." }.fetch(task)
      end
      revision = Digest::SHA256.hexdigest([site.id, site.host, task, provider, input].to_json)
      Approval.new(provider, scope, cost, revision)
    end

    def self.enabled?(site, task)
      return DataForSeoCollection.enabled?(site, task) if data_for_seo?(site, task)

      ENV["LOCALSEODATA_API_KEY"].present? && ENV["LOCALSEODATA_SITE_ID"] == site.id.to_s &&
        ENV["LOCALSEODATA_SITE_HOST"] == site.host && KINDS.key?(task) &&
        ENV["LOCALSEODATA_ALLOWED_TASKS"].to_s.split(",").map(&:strip).include?(task) &&
        settings(site, task).present?
    end

    def self.scheduled?(site, task)
      return DataForSeoCollection.enabled?(site, task) && ENV["DATAFORSEO_#{task}_SCHEDULED"] == "true" if data_for_seo?(site, task)

      enabled?(site, task) && ENV["LOCALSEODATA_SCHEDULED_TASKS"].to_s.split(",").map(&:strip).include?(task)
    end

    def self.settings(site, task)
      return LocalServices.settings if task == "M4"

      name = ENV["LOCALSEODATA_BUSINESS_NAME"].to_s.strip
      return if name.blank? || name.length > 160

      if %w[M2 M3].include?(task)
        place = ENV["LOCALSEODATA_PLACE_ID"].to_s.strip
        location = ENV["LOCALSEODATA_LOCATION"].to_s.strip
        return unless place.match?(/\A[A-Za-z0-9_-]{10,160}\z/) && location.present? && location.length <= 160

        payload = { business_name: name, location: location, place_id: place }
        payload.merge!(sort: "newest", limit: Reviews::LIMIT) if task == "M2"
        payload
      elsif task == "E3"
        Citations.input(name: name, address: ENV["LOCALSEODATA_ADDRESS"], phone: ENV["LOCALSEODATA_PHONE"], host: site.host)
      end
    end

    def self.receipt(site, task, day)
      return unless KINDS.key?(task)

      providers = %w[M2 M3].include?(task) ? [PROVIDER, DataForSeoCollection::PROVIDER] : [PROVIDER]
      site.source_snapshots.where(provider: providers, external_id: "#{task}-#{day}").order(:id).first
    end

    def self.data_for_seo?(site, task)
      %w[M2 M3].include?(task) && DataForSeoCollection.bound?(site, task)
    end

    def self.call(site:, template:, day:)
      task = template.key
      return unless enabled?(site, task)

      if data_for_seo?(site, task)
        collector = task == "M2" ? DataForSeoReviews : DataForSeoProfile
        return collector.collect(site, template, day)
      end

      input = settings(site, task)
      scope = case task
      when "M3"
        Digest::SHA256.hexdigest([site.host, input.fetch(:place_id)].to_json)
      when "M4"
        LocalServices.scope_digest(site, input)
      else
        Digest::SHA256.hexdigest(input.to_json)
      end
      metrics = { "kind" => KINDS.fetch(task), "host" => site.host, "period_on" => day.iso8601,
        "scope_digest" => scope, "state" => "collecting" }
      metrics["sandbox"] = ENV["LOCALSEODATA_API_KEY"].start_with?("sk_test_") if %w[M3 M4 E3].include?(task)
      metrics.merge!("query" => input.fetch(:keyword), "market" => input.fetch(:location)) if task == "M4"
      return if %w[M2 M3].include?(task) && receipt(site, task, day)&.provider == DataForSeoCollection::PROVIDER

      snapshot = site.source_snapshots.create_or_find_by!(provider: PROVIDER, external_id: "#{task}-#{day}") do |record|
        record.assign_attributes(title: "#{template.name} · provider collection",
          observed_on: Time.current.in_time_zone(site.time_zone).to_date,
          scope: "Local SEO Data sample for #{site.host} and the reporting period ending #{day}.", metrics: metrics)
      end
      unless snapshot.previously_new_record?
        return :pending if snapshot.metrics["state"] == "collecting" && snapshot.updated_at > 10.minutes.ago

        return
      end

      request = task == "M4" ? input.slice(:keyword, :location) : input
      data = Client.new.collect(task, request)
      summary = case task
      when "M2" then Reviews.summarize(data, day: day, zone: site.time_zone, place_id: input.fetch(:place_id))
      when "M3" then BusinessProfile.summary(data, place_id: input.fetch(:place_id), site: site)
      when "M4" then LocalServices.summarize(data, input: input, site: site)
      when "E3" then Citations.summarize(data)
      end
      snapshot.update!(metrics: metrics.merge(summary).merge("state" => "captured"))
      nil
    rescue Client::Unavailable
      snapshot.update!(metrics: metrics.merge("state" => "unconfirmed"))
      nil
    end
  end
end
