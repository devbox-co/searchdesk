require "open3"

module SeoWorkflows
  class BrainVaultDownload
    class Unavailable < StandardError; end
    class NoEvidence < StandardError; end
    class InvalidVault < StandardError
      attr_reader :issues, :total

      def initialize(report)
        @issues = report.fetch("issues")
        @total = report.fetch("total")
        super("The Local SEO Brain vault failed validation")
      end
    end

    UPSTREAM = "/opt/local-seo-brain".freeze

    def self.build(site, origin:)
      now = Time.current
      as_of = now.in_time_zone(site.time_zone).to_date
      bundle = EvidenceBundle.new(site).build(vault: true)
      summaries = BrainReviewSummaries.new(site, as_of: as_of).build
      bundle["review_summaries"] = summaries if summaries
      profiles = BrainProfileChanges.new(site, as_of: as_of).build
      bundle["profile_changes"] = profiles if profiles.any?
      profile_imports = BusinessProfileJsonImport.new(site).vault_entries(as_of: as_of)
      bundle["profile_imports"] = profile_imports if profile_imports.any?
      citations = BrainCitationAudits.new(site, now: now).build
      bundle["citation_audits"] = citations if citations
      sources = BrainSourceNotes.new(site, as_of: as_of).build
      bundle["source_notes"] = sources if sources.any?
      bundle["action_plan"] = BrainActionPlan.new(bundle, as_of: as_of).build
      package(bundle, origin: origin, as_of: as_of)
    end

    def self.build_demo
      bundle = JSON.parse(Rails.root.join("lib/seo_brain/demo_evidence.json").read)
      as_of = Time.iso8601(bundle.fetch("generated_at")).to_date
      bundle["action_plan"] = BrainActionPlan.new(bundle, as_of: as_of).build
      package(bundle, origin: "https://searchdesk.example", as_of: as_of, demo: true)
    rescue Errno::ENOENT, JSON::ParserError
      raise Unavailable
    end

    def self.package(bundle, origin:, as_of:, demo: false)
      arguments = [UPSTREAM, bundle.fetch("site_host"), origin, as_of.iso8601]
      arguments << "--demo" if demo
      output, _, status = Open3.capture3("python3", "-E", "-s", "-B",
        Rails.root.join("lib/seo_brain/pack_vault.py").to_s, *arguments,
        stdin_data: JSON.pretty_generate(bundle), binmode: true)
      raise NoEvidence if status.exitstatus == 3
      raise InvalidVault.new(JSON.parse(output)) if status.exitstatus == 4
      raise Unavailable unless status.success?

      output
    rescue Errno::ENOENT, JSON::ParserError
      raise Unavailable
    end
    private_class_method :package
  end
end
