module SeoWorkflows
  class CompetitorReviews
    class Unavailable < StandardError; end

    PROVIDER = LocalSeoData::DataForSeoCollection::PROVIDER
    KIND = "competitor_reviews"
    PURPOSE = "p2-competitor-reviews"
    COLLECTOR = LocalSeoData::DataForSeoReviews
    Preview = Data.define(:fields, :token, :blocked_reason)

    def self.scope(site)
      site.source_snapshots.where(provider: PROVIDER).where("metrics->>'host' = ? AND metrics->>'kind' = ?", site.host, KIND)
    end

    def self.enabled?(site)
      LocalSeoData::DataForSeoCollection.enabled?(site, "M2")
    end

    def self.subject(site, capture, cid)
      return unless cid.is_a?(String) && cid.match?(/\A[1-9][0-9]{0,19}\z/) && cid.to_i < 2**64

      listing = Array(capture.evidence.dig(Tracking::GoogleLocalPack::KEY, "listings")).find { |item| item["cid"] == cid }
      series = capture.tracking_series
      code = Integer(series.settings["location_code"].to_s, 10, exception: false)
      market = series.settings["location"]
      own = Tracking::GooglePlacement.profile_for(site)
      return unless listing && code&.between?(1, 2_147_483_647) && market.present? && own&.cid.to_s != cid

      { "kind" => KIND, "host" => site.host, "capture_id" => capture.id, "cid" => cid,
        "listing_name" => listing.fetch("name"), "location_code" => code, "market" => market,
        "depth" => COLLECTOR::DEPTH, "time_zone" => site.time_zone }
    end

    def self.preview(site, capture, cid, owner)
      fields = approved_fields!(site, capture, cid, owner.id)
      existing = site.source_snapshots.find_by(provider: PROVIDER, external_id: key(fields))
      if existing
        return Preview.new(fields, nil, "This listing already has a reserved review sample for the week in this market.")
      end

      Preview.new(fields, verifier.generate(fields, purpose: PURPOSE, expires_in: 15.minutes), nil)
    end

    def self.request!(site, capture, owner, token)
      approval = verifier.verified(token.to_s, purpose: PURPOSE)
      unless approval
        raise Unavailable, "Review the current sample preview before approving a billable task."
      end

      snapshot, created = site.with_lock do
        fields = approved_fields!(site, capture.reload, approval["cid"], owner.id)
        raise Unavailable, "The approved scope changed. Review the current listing again." unless fields == approval

        Tracking::DataForSeoBudget.lock!
        external_id = key(fields)
        existing = site.source_snapshots.find_by(provider: PROVIDER, external_id: external_id)
        next [existing, false] if existing
        if Tracking::DataForSeoBudget.daily_full?(Time.current) || Tracking::DataForSeoBudget.rolling_full?(Time.current)
          raise Unavailable, "The configured DataForSEO task limit has been reached."
        end

        record = site.source_snapshots.create!(provider: PROVIDER, external_id: external_id,
          title: "#{fields.fetch('listing_name')} · competitor Google reviews", observed_on: today(site),
          scope: "Owner-approved aggregate Google reviews for a P2 listing in the sampled market.",
          metrics: fields.merge("state" => "queued"))
        [record, true]
      end
      SeoCompetitorReviewsJob.perform_later(snapshot.id) if created
      snapshot
    rescue ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError
      # The workflow worker finds queued receipts even if job enqueueing fails.
      snapshot
    end

    def self.advance(snapshot)
      pending_input = snapshot.with_lock do
        metrics = snapshot.metrics
        state = metrics["state"]
        next unless snapshot.provider == PROVIDER && metrics["kind"] == KIND && state.in?(%w[queued collecting submitted])

        site = snapshot.site.reload
        if snapshot.created_at <= COLLECTOR::MAX_WAIT.ago
          snapshot.update!(metrics: metrics.except("task_id").merge("state" => "unconfirmed"))
          next
        end
        next if state == "collecting"

        capture = CompetitorPacks.scope(site).find_by(id: metrics["capture_id"])
        owner_id = metrics["owner_id"]
        unless enabled?(site) && capture && subject(site, capture, metrics["cid"]) == metrics.slice(*subject_keys) &&
            site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
          snapshot.update!(metrics: metrics.except("task_id").merge("state" => "cancelled"))
          next
        end

        day = Date.iso8601(metrics.fetch("period_on"))
        input = { cid: metrics.fetch("cid"), location_code: metrics.fetch("location_code") }
        if state == "submitted"
          own_place = LocalSeoData::DataForSeoCollection.settings("M2").fetch(:place_id)
          COLLECTOR.poll_submitted(snapshot, site, day, input, tag: tag(snapshot), exclude_place: own_place)
        elsif snapshot.created_at < 30.minutes.ago || day != previous_week(site)
          snapshot.update!(metrics: metrics.merge("state" => "cancelled"))
        else
          snapshot.update!(metrics: metrics.merge("state" => "collecting"))
          next input
        end
        nil
      end
      COLLECTOR.submit(snapshot, pending_input, tag: tag(snapshot)) if pending_input
    end

    def self.poll_pending
      SourceSnapshot.where(provider: PROVIDER)
        .where("metrics->>'kind' = ? AND metrics->>'state' IN (?)", KIND, %w[queued collecting submitted])
        .find_each { |snapshot| advance(snapshot) }
    end

    def self.status(snapshot)
      { "queued" => "Queued for the worker", "collecting" => "Awaiting submission confirmation",
        "submitted" => "Processing at DataForSEO", "captured" => "Review sample saved",
        "cancelled" => "Approval or collection scope expired", "unconfirmed" => "Provider response unconfirmed" }
        .fetch(snapshot.metrics["state"])
    end

    def self.comparison(snapshot)
      metrics = snapshot.metrics
      return unless metrics["state"] == "captured"

      day = Date.iso8601(metrics.fetch("period_on"))
      weeks = metrics.fetch("records").index_by { |record| record.fetch("week_ending") }
      before = weeks[(day - 7).iso8601]
      after = weeks[day.iso8601]
      return "Two complete weeks are needed to compare review activity." unless [before, after].all? { |week| week&.fetch("complete_coverage") }

      message = "Weeks ending #{day - 7} and #{day}: #{before.fetch('new_reviews')} → #{after.fetch('new_reviews')} new reviews."
      ratings = [before["average_rating"], after["average_rating"]]
      return "#{message} Average rating is unavailable for at least one week." unless ratings.all?

      "#{message} Average rating #{ratings.first} → #{ratings.last} out of 5."
    end

    def self.report_rows(site, range)
      scope(site).where("metrics->>'period_on' BETWEEN ? AND ? AND metrics->>'state' = 'captured'", range.begin.iso8601, range.end.iso8601)
        .order(observed_on: :desc, id: :desc).limit(50)
        .uniq { |sample| sample.metrics.values_at("cid", "location_code") }.first(15).map do |sample|
          fields = sample.metrics
          { "source" => "DataForSEO · Competitor Google reviews",
            "text" => "#{fields.fetch('listing_name')} · #{fields.fetch('market')}. #{comparison(sample)}",
            "path" => Rails.application.routes.url_helpers.source_snapshot_path(sample) }
        end
    end

    def self.approved_fields!(site, capture, cid, owner_id)
      fields = subject(site, capture, cid)
      unless fields && enabled?(site) && site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
        raise Unavailable, "Select a competitor from this site’s saved local pack and connect DataForSEO for M2."
      end

      fields.merge("owner_id" => owner_id, "period_on" => previous_week(site).iso8601)
    end

    def self.subject_keys
      %w[kind host capture_id cid listing_name location_code market depth time_zone]
    end

    def self.previous_week(site) = today(site).beginning_of_week(:monday) - 1
    def self.today(site) = Time.current.in_time_zone(site.time_zone).to_date
    def self.tag(snapshot) = "searchdesk-p2-#{snapshot.id}"
    def self.key(fields) = "P2-reviews-#{fields.fetch('cid')}-#{fields.fetch('location_code')}-#{fields.fetch('period_on')}"
    def self.verifier = Rails.application.message_verifier(PURPOSE)

    private_class_method :approved_fields!, :subject_keys, :previous_week, :today, :tag, :key, :verifier
  end
end
