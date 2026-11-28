module Tracking
  class ProspectSearch
    PROVIDER = "DataForSEO prospect search"
    DIRECTORIES = %w[yell.com thomsonlocal.com yelp.co.uk yelp.com yellowpages.com bbb.org].freeze
    MODES = {
      "lookup" => ["provider_status", "lookup_provider"],
      "citations" => ["citation_status", "citation_provider"]
    }.freeze

    def self.settings(site)
      return unless DataForSeo.enabled? && ENV["DATAFORSEO_P1_SITE_ID"] == site.id.to_s && ENV["DATAFORSEO_P1_SITE_HOST"] == site.host
      return unless site.rank_location_verified_at && site.rank_location_name.present? && site.rank_location_code.to_i.positive?

      { "location" => site.rank_location_name, "location_code" => site.rank_location_code }
    end

    def self.approval(site)
      scope = settings(site)
      scope&.merge("revision" => Digest::SHA256.hexdigest(scope.to_json))
    end

    def self.scope_for_approval(site, revision)
      scope = approval(site)
      scope.except("revision") if scope && scope["revision"] == revision
    end

    def self.claim(audit, mode)
      status, provider = MODES.fetch(mode)
      audit.class.transaction do
        DataForSeoBudget.lock!
        audit.with_lock do
          next unless audit[status] == "queued" && audit[provider] == "dataforseo"

          site = audit.site.reload
          now = Time.current
          today = now.in_time_zone(site.time_zone).to_date
          owner = mode == "lookup" ? audit.requested_by_id : audit.citation_requested_by_id
          due = mode == "lookup" ? audit.requested_on : audit.citation_requested_on
          scope = settings(site)
          query = mode == "lookup" ? audit.keyword : audit.business_name
          valid = plain_query?(query) && scope && scope == audit.dataforseo_scopes[mode] && due == today && audit.site_host == site.host &&
            site.workspace.memberships.exists?(user_id: owner, role: "owner")
          if !valid || DataForSeoBudget.daily_full?(now) || DataForSeoBudget.rolling_full?(now)
            attributes = { status => "failed" }
            attributes[:citation_inputs] = nil if mode == "citations"
            audit.update!(attributes)
            next
          end

          # Reserve permanently before making the paid request. Unconfirmed requests use the same budget.
          site.source_snapshots.create!(provider: PROVIDER, external_id: "prospect-#{audit.id}-#{mode}", observed_on: today,
            title: "Prospect search reservation", scope: "One DataForSEO search reserved for a private prospect audit.",
            metrics: { "host" => site.host, "kind" => mode })
          attributes = { status => "submitting" }
          inputs = audit.citation_inputs if mode == "citations"
          attributes.merge!(citation_started_at: now, citation_inputs: nil) if mode == "citations"
          audit.update!(attributes)
          [query, scope, inputs]
        end
      end
    end

    def self.plain_query?(query)
      query.is_a?(String) && query.present? && !query.match?(/[:+%[:cntrl:]]/)
    end

    def self.lookup_summary(items, audit, scope)
      organic = items.find do |item|
        next unless item["type"] == "organic" && item["rank_group"].is_a?(Integer) && item["rank_group"].between?(1, 10)
        url = ResultUrl.parse(item["url"])
        url && ResultUrl.host_matches?(audit.target_host, url.host)
      end
      pack = GoogleLocalPack.read(items)
      matching = items.select do |item|
        next unless item["type"] == "local_pack" && item["is_paid"] == false
        url = ResultUrl.parse(item["url"])
        url && ResultUrl.host_matches?(audit.target_host, url.host)
      end
      match = pack.fetch("listings").find { |listing| matching.one? && matching.first["cid"] == listing["cid"] }
      report = { "market" => scope.fetch("location"), "pack_coverage" => pack["coverage"],
        "organic_positions" => organic ? [{ "keyword" => audit.keyword, "rank" => organic.fetch("rank_group") }] : [],
        "competitors" => LocalSeoData::ProspectSummary.build("competitors" => pack.fetch("listings").reject { |item| matching.any? { |own| own["cid"] == item["cid"] } }
          .map { |item| item.merge("reviews_count" => item["reviews"]) }).fetch("competitors") }
      if match
        report.merge!("rating" => match["rating"], "reviews_count" => match["reviews"])
        report["local_pack_position"] = pack.fetch("listings").index(match) + 1 if pack["coverage"] == "top_three"
      end
      report.compact
    end

    def self.citation_summary(items, scope, audit, inputs, reader: SiteAudits::ProspectDirectoryReader)
      expected = inputs.merge("name" => audit.business_name)
      remaining = 4
      urls = items.select { |item| item["type"] == "organic" }.filter_map { |item| ResultUrl.parse(item["url"]) }
      records = DIRECTORIES.map do |host|
        candidates = urls.select { |url| url.scheme == "https" && url.port == 443 && ResultUrl.host_matches?(host, url.host) &&
          url.path.present? && url.path != "/" && url.query.nil? }.uniq(&:path)
        matched = candidates.take([remaining, 2].min).filter_map do |url|
          remaining -= 1
          page = reader.new(url).call
          next unless page

          findings = page.fetch("records").filter_map { |fields| verified_flags(fields, expected) }
          [page.fetch("page"), findings.first] if findings.one?
        end.to_h
        issues = matched.values.flatten.uniq
        issues << "duplicate_listings" if matched.many?
        { "directory" => host, "candidate_count" => candidates.size, "verified_count" => matched.size, "issues" => issues }
      end
      { "market" => scope.fetch("location"), "records" => records }
    end

    def self.verified_flags(fields, expected)
      comparisons = %w[name address phone].to_h do |field|
        before = normalized(expected[field], field)
        after = normalized(fields[field], field)
        [field, after.present? ? before == after : nil]
      end
      return unless comparisons.values.count(true) >= 2

      comparisons.filter_map { |field, agrees| "#{field}_mismatch" if agrees == false }
    end

    def self.normalized(value, field)
      return unless value.is_a?(String) && value.bytesize <= 512

      normal = value.unicode_normalize(:nfkc).downcase
      field == "phone" ? normal.gsub(/[^0-9]/, "") : normal.gsub(/[^[:alnum:]]+/, " ").squish
    end
    private_class_method :verified_flags, :normalized
  end
end
