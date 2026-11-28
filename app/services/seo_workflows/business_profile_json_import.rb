require "uri"

module SeoWorkflows
  class BusinessProfileJsonImport
    include Rails.application.routes.url_helpers

    class InvalidExport < StandardError; end

    KIND = "gbp_location_json"
    TITLE = "Business Profile JSON import"
    PURPOSE = "gbp-location-json-preview"
    FIELDS = LocalSeoData::BusinessProfile::LABELS
    RESOURCE = %r{\A(?:accounts/(?<account>[0-9]{1,30})/)?locations/(?<location>[0-9]{1,30})\z}

    def initialize(site)
      @site = site
    end

    def preview(upload:, observed_on:)
      day = Date.iso8601(observed_on.to_s)
      raise InvalidExport, "The observation date must be on or before today." if day > Time.current.in_time_zone(@site.time_zone).to_date
      raise InvalidExport, "Choose a Google Business Profile location JSON file." unless upload.is_a?(ActionDispatch::Http::UploadedFile)

      bytes = upload.read(EvidenceImport::MAX_BYTES + 1).to_s.force_encoding(Encoding::UTF_8)
      unless bytes.valid_encoding? && bytes.present? && bytes.bytesize <= EvidenceImport::MAX_BYTES
        raise InvalidExport, "Use a non-empty UTF-8 JSON file up to 256 KiB."
      end

      profile = location(JSON.parse(bytes.delete_prefix("\uFEFF")))
      resource = RESOURCE.match(profile["name"].to_s)
      title = profile["title"]
      website = website_host(profile["websiteUri"])
      unless resource && title.is_a?(String) && title.present? && title.bytesize <= 500 && !title.match?(/[[:cntrl:]]/)
        raise InvalidExport, "The file needs a Google location resource name and business title."
      end
      verify_listing!(resource, website)

      fingerprint = Digest::SHA256.hexdigest(bytes)
      saved = receipts.find_by(external_id: reference(fingerprint))
      {
        "observed_on" => (saved&.observed_on || day).iso8601,
        "fingerprint" => fingerprint,
        "resource" => resource[0],
        "listing_title" => title.squish,
        "website" => website,
        "fields" => {
          "name" => "present", "website" => "present",
          "address" => coverage(profile, "storefrontAddress"),
          "phone" => coverage(profile, "phoneNumbers"),
          "categories" => coverage(profile, "categories"),
          "hours" => coverage(profile, "regularHours")
        }
      }
    rescue Date::Error
      raise InvalidExport, "Enter an observation date in YYYY-MM-DD format."
    rescue JSON::ParserError
      raise InvalidExport, "The file is not valid JSON."
    end

    def preview_token(reading, owner:)
      preview_storage(owner).issue(reading)
    end

    def save!(token, owner:)
      reading = preview_storage(owner).read(token, max_bytes: 8.kilobytes)
      verify_listing!(RESOURCE.match(reading.fetch("resource")), reading.fetch("website"))
      identity = { provider: EvidenceImport::PROVIDER, external_id: reference(reading.fetch("fingerprint")) }
      @site.source_snapshots.find_by(identity) || @site.source_snapshots.create_or_find_by!(identity) do |snapshot|
        snapshot.assign_attributes(title: TITLE, observed_on: reading.fetch("observed_on"),
          scope: "Owner-confirmed Google Business Profile location export for #{@site.host}.",
          metrics: reading.except("observed_on", "fingerprint", "resource").merge("kind" => KIND, "host" => @site.host))
      end
    rescue EvidenceUploadPreview::Invalid => error
      raise InvalidExport, error.message
    end

    def vault_entries(as_of:)
      receipts.where(observed_on: (..as_of)).order(observed_on: :desc, id: :desc).limit(30).map do |snapshot|
        fields = snapshot.metrics.fetch("fields")
        captured = ["Listing · #{snapshot.metrics.fetch('listing_title')}", "Website · #{snapshot.metrics.fetch('website')}"]
        gaps = []
        FIELDS.each do |key, label|
          status = fields.fetch(key)
          (status == "unavailable" ? gaps : captured) << "#{label} · #{self.class.field_status(status)}"
        end
        { "id" => snapshot.id, "date" => snapshot.observed_on.iso8601, "label" => TITLE,
          "source_path" => source_snapshot_path(snapshot), "captured" => captured, "gaps" => gaps }
      end
    end

    def self.field_status(status)
      { "present" => "Supplied", "empty" => "Returned empty", "unavailable" => "Unavailable in this export" }.fetch(status)
    end

    private

    def receipts
      @site.source_snapshots.where(provider: EvidenceImport::PROVIDER)
        .where("metrics->>'kind' = ? AND metrics->>'host' = ?", KIND, @site.host)
    end

    def location(data)
      if data.is_a?(Hash) && data.key?("locations")
        locations = data["locations"]
        data = locations.first if locations.is_a?(Array) && locations.one? && data["nextPageToken"].blank?
      end
      return data if data.is_a?(Hash) && !data.key?("locations")

      raise InvalidExport, "Use a JSON export containing exactly one Business Profile location."
    end

    def website_host(value)
      uri = URI.parse(value.to_s)
      if uri.is_a?(URI::HTTP) && uri.userinfo.nil? && uri.port == uri.default_port
        uri.host&.downcase&.delete_suffix(".")
      end
    rescue URI::Error
      nil
    end

    def verify_listing!(resource, website)
      selected = selected_location
      return if website && website.delete_prefix("www.") == @site.host.delete_prefix("www.") &&
        (!selected || (resource[:location] == selected.location_id &&
          (resource[:account].nil? || resource[:account] == selected.account_id)))

      raise InvalidExport, "The export does not match the website and listing of the selected site."
    end

    def coverage(profile, key)
      return "unavailable" unless profile.key?(key)

      value = profile[key]
      return "empty" if value.nil?
      return "unavailable" unless value.is_a?(Hash)

      value.values.any?(&:present?) ? "present" : "empty"
    end

    def reference(fingerprint)
      "v1-#{KIND}-#{fingerprint}-#{Digest::SHA256.hexdigest(@site.host).first(16)}"
    end

    def preview_storage(owner)
      selected = selected_location
      EvidenceUploadPreview.new(purpose: PURPOSE,
        scope: [@site.workspace_id, @site.id, @site.host, owner.id, selected&.id, selected&.account_id, selected&.location_id])
    end

    def selected_location
      connection = @site.business_profile_connection
      connection if connection&.site_host == @site.host && connection.location_id.present?
    end
  end
end
