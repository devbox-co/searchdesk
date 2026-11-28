module SeoWorkflows
  class CitationChecklist
    class Unavailable < StandardError; end

    IMPORT = EvidenceImport::PROVIDER
    LIVE = LocalSeoData::Collection::PROVIDER
    ACTIONS = {
      "address_mismatch" => "Update the listing to the correct business address.",
      "phone_mismatch" => "Update the listing to the primary business phone number.",
      "duplicate_listings" => "Ask the directory to merge or remove the duplicate listings.",
      "name_mismatch" => "Update the listing to the correct public business name.",
      "missing_listing" => "Find and claim the correct listing, or submit the business to the directory."
    }.freeze
    PRIORITIES = %w[Critical Important Monitor].freeze

    Audit = Data.define(:snapshot, :scope, :directories)
    Entry = Data.define(:baseline, :directory, :issue, :priority, :mark, :followup, :followup_state, :confirmed) do
      def status_label
        return "Confirmed" if confirmed

        mark ? "Fix marked · awaiting confirmation" : "Open"
      end

      def followup_label
        { clear: "Confirming evidence", present: "Issue still present", inconclusive: "Inconclusive follow-up" }.fetch(followup_state)
      end

      def followup_anchor
        "directory-#{directory}" if followup.metrics.fetch("records").any? { |record| record["directory"] == directory }
      end
    end

    def self.priority(issues, tier)
      return 0 if issues.intersect?(%w[address_mismatch phone_mismatch duplicate_listings])

      tier < 3 ? 1 : 2
    end

    def self.mark!(site:, owner:, snapshot_id:, directory:, issue:)
      site.with_lock do
        unless site.workspace.memberships.exists?(role: "owner", user: owner)
          raise Unavailable, "A workspace owner must mark citation fixes."
        end

        identity = { source_snapshot_id: snapshot_id, directory: directory, issue: issue }
        existing = site.citation_fixes.find_by(identity) if [snapshot_id, directory, issue].all? { |value| value.is_a?(String) }
        return existing if existing && existing.source_snapshot.metrics["host"] == site.host

        entry = new(site).entries.find do |candidate|
          candidate.mark.nil? && candidate.baseline.id.to_s == snapshot_id &&
            candidate.directory == directory && candidate.issue == issue
        end
        raise Unavailable, "The finding changed or is no longer open. Review the current checklist." unless entry

        site.citation_fixes.create_or_find_by!(identity) { |mark| mark.marked_by = owner }
      end
    end

    def initialize(site, now: Time.current)
      @site = site
      @today = now.in_time_zone(site.time_zone).to_date
    end

    def entries(saved_audits = audits)
      groups = saved_audits.group_by(&:scope)
      by_id = groups.values.flatten.index_by { |audit| audit.snapshot.id }
      tracked = @site.citation_fixes.where(source_snapshot_id: by_id.keys).order(:id).map do |mark|
        baseline = by_id.fetch(mark.source_snapshot_id)
        followups = groups.fetch(baseline.scope).select do |audit|
          audit.snapshot.observed_on > [baseline.snapshot.observed_on, mark.created_at.in_time_zone(@site.time_zone).to_date].max
        end
        confirmation = followups.find { |audit| self.class.finding(audit.directories[mark.directory], mark.issue) == :clear }
        entry(baseline, mark.directory, mark.issue, mark: mark, followup: confirmation || followups.last, confirmed: confirmation.present?)
      end

      awaiting = tracked.reject(&:confirmed).map do |item|
        [by_id.fetch(item.baseline.id).scope, item.directory, item.issue]
      end.to_set
      open = groups.flat_map do |scope, history|
        latest_findings(history).filter_map do |(directory, issue), baseline|
          next if awaiting.include?([scope, directory, issue])

          later = history.select { |audit| audit.snapshot.observed_on > baseline.snapshot.observed_on }
          next if later.any? { |audit| self.class.finding(audit.directories[directory], issue) == :clear }

          entry(baseline, directory, issue, followup: later.last)
        end
      end
      (open + tracked).sort_by do |item|
        [item.confirmed ? 1 : 0, item.priority, item.directory, item.issue, -item.baseline.id]
      end
    end

    def self.finding(row, issue)
      return :inconclusive unless row && !row["unverified"] && row["comparable"] != false
      return :present if row.fetch("issues").include?(issue)
      return :inconclusive if row.fetch("issues").include?("missing_listing")
      return :inconclusive if Array(row["unverified_fields"]).any? { |field| "#{field}_mismatch" == issue }

      :clear
    end

    def audits
      @site.source_snapshots.where(provider: [IMPORT, LIVE], observed_on: ..@today)
        .where("metrics->>'kind' = 'citation_audit' AND metrics->>'host' = ?", @site.host)
        .where("jsonb_typeof(metrics->'records') = 'array'").order(:observed_on, :id).filter_map do |snapshot|
        metrics = snapshot.metrics
        scope = if snapshot.provider == LIVE
          next unless metrics["state"] == "captured" && metrics["scope_digest"].present?

          [LIVE, metrics["scope_digest"], metrics["sandbox"]]
        else
          [IMPORT, metrics["comparison_scope"]]
        end
        Audit.new(snapshot, scope, metrics.fetch("records").index_by { |record| record.fetch("directory") })
      end
    end

    private

    def latest_findings(history)
      history.each_with_object({}) do |audit, findings|
        audit.directories.each do |directory, row|
          next if row["unverified"] || row["comparable"] == false

          row.fetch("issues").each do |issue|
            findings[[directory, issue]] = audit if ACTIONS.key?(issue)
          end
        end
      end
    end

    def entry(baseline, directory, issue, mark: nil, followup: nil, confirmed: false)
      tier = baseline.directories.fetch(directory).fetch("tier")
      state = self.class.finding(followup.directories[directory], issue) if followup
      Entry.new(baseline.snapshot, directory, issue, self.class.priority([issue], tier), mark, followup&.snapshot, state, confirmed)
    end
  end
end
