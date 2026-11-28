require "csv"

module SeoWorkflows
  class CitationCsvImport
    KIND = "citation_audit"
    TITLE = "Citation CSV import"
    IDENTITY_HEADERS = %w[business_name business_website].freeze
    REQUIRED_HEADERS = (IDENTITY_HEADERS + %w[directory listing_key status tier name_match address_match phone_match]).freeze
    OPTIONAL_HEADERS = %w[listing_url comparison_scope].freeze
    MAX_ROWS = 100

    def initialize(site, owner:)
      @site = site
      @preview = EvidenceUploadPreview.new(purpose: "citation-csv-preview",
        scope: [site.workspace_id, site.id, site.host, site.name, owner.id])
    end

    def preview(upload:, observed_on:)
      day = Date.iso8601(observed_on.to_s)
      invalid!("The observation date must be on or before today.") if day > Time.current.in_time_zone(@site.time_zone).to_date
      invalid!("Choose a citation audit CSV file.") unless upload.is_a?(ActionDispatch::Http::UploadedFile)
      bytes = upload.read(EvidenceImport::MAX_BYTES + 1).to_s.force_encoding(Encoding::UTF_8)
      unless bytes.valid_encoding? && bytes.present? && bytes.bytesize <= EvidenceImport::MAX_BYTES
        invalid!("Use a non-empty UTF-8 CSV file up to 256 KiB.")
      end

      rows = audit_rows(bytes)
      summary = StructuredEvidence.summarize(KIND, rows, day)
      records = summary.fetch("records").sort_by do |row|
        issues, tier, directory = row.values_at("issues", "tier", "directory")
        [issues.empty? ? CitationChecklist::PRIORITIES.size : CitationChecklist.priority(issues, tier), tier, directory]
      end
      fingerprint = Digest::SHA256.hexdigest(bytes)
      saved = @site.source_snapshots.find_by(identity(fingerprint))
      reading = summary.merge("records" => records, "observed_on" => (saved&.observed_on || day).iso8601,
        "fingerprint" => fingerprint, "export_rows" => rows.size)
      [reading, @preview.issue(reading)]
    rescue Date::Error
      invalid!("Enter an observation date in YYYY-MM-DD format.")
    rescue CSV::MalformedCSVError
      invalid!("The file is not a valid CSV.")
    end

    def save!(token)
      reading = @preview.read(token, max_bytes: EvidenceImport::MAX_BYTES)
      key = identity(reading.fetch("fingerprint"))
      @site.source_snapshots.find_by(key) || @site.source_snapshots.create_or_find_by!(key) do |snapshot|
        snapshot.assign_attributes(title: TITLE, observed_on: reading.fetch("observed_on"),
          scope: "Owner-confirmed citation audit for #{@site.host}.",
          metrics: reading.except("observed_on", "fingerprint").merge("kind" => KIND, "host" => @site.host))
      end
    rescue EvidenceUploadPreview::Invalid => error
      invalid!(error.message)
    end

    private

    def audit_rows(bytes)
      table = CSV.parse(bytes.delete_prefix("\uFEFF"), headers: true, skip_blanks: true,
        header_converters: ->(name) { name.to_s.strip.downcase })
      headers = table.headers
      unless headers.uniq == headers && (REQUIRED_HEADERS - headers).empty? &&
          (headers - REQUIRED_HEADERS - OPTIONAL_HEADERS).empty? && table.all? { |row| row.headers == headers }
        invalid!("Use the required E3 columns and the optional columns shown on the upload form.")
      end
      invalid!("Use 1 to #{MAX_ROWS} rows.") unless (1..MAX_ROWS).cover?(table.size)

      rows = table.map(&:to_h)
      unless rows.all? { |row| matches_site?(row) }
        invalid!("The export business name and website must match the selected site on every row.")
      end
      rows
    end

    def matches_site?(row)
      host = Site.normalize_hostname(row.fetch("business_website"))
      Site::HOST_FORMAT.match?(host) && host.delete_prefix("www.") == @site.host.delete_prefix("www.") &&
        row.fetch("business_name").to_s.squish.casecmp?(@site.name.squish)
    end

    def identity(fingerprint)
      site_host = Digest::SHA256.hexdigest(@site.host).first(16)
      { provider: EvidenceImport::PROVIDER, external_id: "citation-csv-v1-#{fingerprint}-#{site_host}" }
    end

    def invalid!(message)
      raise EvidenceImport::InvalidExport, message
    end
  end
end
