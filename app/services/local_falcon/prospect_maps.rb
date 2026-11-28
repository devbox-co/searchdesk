module LocalFalcon
  class ProspectMaps
    GRID_PROVIDER = "Local Falcon prospect grid"
    PURPOSE = "p1-prospect-maps"
    Preview = Data.define(:name, :place, :center, :size, :radius, :token) do
      def credits = size**2
    end

    def initialize(audit)
      @audit = audit
      @site = audit.site
    end

    def ready?
      ScanCollection.revision(@site).present?
    end

    def receipt
      @site.source_snapshots.where(provider: ScanCollection::PROVIDER)
        .where("metrics->>'prospect_audit_id' = ? AND metrics->>'host' = ?", @audit.id.to_s, @audit.site_host).first
    end

    def grid
      if (request = receipt)
        snapshot = @site.source_snapshots.find_by(provider: GRID_PROVIDER, id: request.metrics["snapshot_id"])
        return snapshot if snapshot && snapshot.metrics["place_id"] == request.metrics["place_id"] && grid_matches?(snapshot)
      end

      if @audit.maps_snapshot_id
        saved = @site.source_snapshots.find_by(provider: GRID_PROVIDER, id: @audit.maps_snapshot_id)
        return saved if saved && grid_matches?(saved)
      end

      return unless Tracking::ResultUrl.host_matches?(@site.host, @audit.target_host)

      MapsSummary.verified_scan_scope(@site).where("lower(keyword) = ?", @audit.keyword.downcase).where(observed_on: ..today)
        .order(observed_on: :desc, id: :desc).limit(20).find { |snapshot| grid_matches?(snapshot) }
    end

    def preview!(owner:, place:, size:, radius:)
      size, radius = ScanCollection.settings(size, radius)
      revision = authorised_revision!(owner.id)
      client = ScanCollection.client_for(@site, revision)
      reader = ReportReader.new(client, @site, place, target_host: @audit.target_host)
      location = reader.verified_google_location
      center = ScanCollection.location_center(location)
      name = location["name"]
      unless name.is_a?(String) && name.present? && name.length <= 255 && !name.match?(/[[:cntrl:]]/)
        raise ScanCollection::Unavailable, "Local Falcon did not supply a usable listing name."
      end

      existing = reader.existing_grid(expected: { keyword: @audit.keyword, grid_size: size, radius: radius, distance_unit: "mi" },
        center: center)
      if existing
        @site.with_lock do
          unless authorised_revision!(owner.id) == revision
            raise ScanCollection::Unavailable, "The connection changed. Review the scan settings again."
          end
          snapshot = self.class.store_grid(@site, existing, @audit.target_host)
          @audit.update!(maps_snapshot_id: snapshot.id)
        end
        return
      end

      token = verifier.generate({ "audit_id" => @audit.id, "owner_id" => owner.id, "keyword" => @audit.keyword,
        "target_host" => @audit.target_host, "revision" => revision, "place_id" => place, "name" => name,
        "center" => center, "size" => size, "radius" => radius }, purpose: PURPOSE, expires_in: 15.minutes)
      Preview.new(name, place, center, size, radius, token)
    end

    def request!(owner:, token:)
      approval = verifier.verified(token.to_s, purpose: PURPOSE)
      reservation = @site.with_lock do
        revision = authorised_revision!(owner.id)
        unless approval && approval.values_at("audit_id", "owner_id", "keyword", "target_host", "revision") ==
            [@audit.id, owner.id, @audit.keyword, @audit.target_host, revision]
          raise ScanCollection::Unavailable, "Review the current Maps scan preview before approving credits."
        end
        return if grid || receipt

        day = today
        if ScanCollection.daily_receipt(@site, day)
          raise ScanCollection::Unavailable, "This site has already reserved a Local Falcon scan today."
        end
        size = approval.fetch("size")
        @site.source_snapshots.create!(provider: ScanCollection::PROVIDER, external_id: "google-maps-#{day}", observed_on: day,
          title: "Prospect Maps scan request", keyword: @audit.keyword, scope: "Owner-approved Google Maps scan for a private prospect audit.",
          metrics: approval.slice("revision", "target_host", "place_id", "name", "center", "size", "radius").merge(
            "host" => @site.host, "prospect_audit_id" => @audit.id, "prospect_owner_id" => owner.id,
            "credits" => size**2, "status" => "queued", "polls" => 0))
      end
      ScanCollection.enqueue!(reservation, owner.id)
    end

    def self.authorised_receipt?(site, receipt, owner_id)
      metrics = receipt.metrics
      metrics["prospect_owner_id"] == owner_id &&
        site.prospect_audits.exists?(id: metrics["prospect_audit_id"], site_host: site.host,
          target_host: metrics["target_host"], keyword: receipt.keyword)
    end

    def self.store_grid(site, captured, target_host)
      row, pins = captured
      row = row.merge(metrics: row.fetch(:metrics).merge(target_host: target_host))
      ScanCollection.store_grid(site, [row, pins], provider: GRID_PROVIDER)
    end

    private

    def authorised_revision!(owner_id)
      revision = ScanCollection.revision(@site)
      return revision if revision && @audit.site_host == @site.host &&
        @site.workspace.memberships.exists?(user_id: owner_id, role: "owner")

      raise ScanCollection::Unavailable, "Verify the selected site’s Local Falcon connection first."
    end

    def grid_matches?(snapshot)
      pins = ScanGrid.new(snapshot).points
      size = MapsSummary.new(snapshot).grid_size
      size && pins.size == size**2 && snapshot.map_grid["place_id"].present? && snapshot.observed_on <= today &&
        snapshot.metrics.fetch("target_host", @audit.target_host) == @audit.target_host &&
        snapshot.keyword.casecmp?(@audit.keyword)
    end

    def today
      Time.current.in_time_zone(@site.time_zone).to_date
    end

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end
  end
end
