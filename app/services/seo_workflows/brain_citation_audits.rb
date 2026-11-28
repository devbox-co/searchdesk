module SeoWorkflows
  class BrainCitationAudits
    include Rails.application.routes.url_helpers

    AUDIT_LIMIT = 30

    def initialize(site, now:)
      @site = site
      @now = now
    end

    def build
      checklist = CitationChecklist.new(@site, now: @now)
      audits = checklist.audits
      return if audits.empty?

      { "as_of" => local_date(@now), "checklist_path" => citation_checklist_seo_workflows_path,
        "audits" => audits.last(AUDIT_LIMIT).reverse.map { |audit| audit_entry(audit) },
        "fixes" => checklist.entries(audits).map { |entry| fix_entry(entry) } }
    end

    private

    def audit_entry(audit)
      snapshot = audit.snapshot
      imported = snapshot.provider == CitationChecklist::IMPORT
      label = if imported && snapshot.title == CitationCsvImport::TITLE
        "Owner-confirmed citation CSV"
      elsif imported
        "Authorised citation audit"
      elsif snapshot.metrics["sandbox"]
        "Local SEO Data · sandbox sample"
      else
        "Local SEO Data"
      end
      { "id" => snapshot.id, "date" => snapshot.observed_on.iso8601, "source" => label,
        "source_path" => source_snapshot_path(snapshot), "scope" => (audit.scope.last if imported),
        "unavailable" => (snapshot.metrics["directories_unavailable"] unless imported),
        "directories" => audit.directories.values.sort_by { |row| [row.fetch("tier"), row.fetch("directory")] }
          .map { |row| directory_entry(row, snapshot) } }.compact
    end

    def directory_entry(row, snapshot)
      coverage = if row["unverified"] || row["comparable"] == false
        "Inconclusive"
      elsif row["unverified_fields"].present?
        "Partial coverage"
      else
        "Checked"
      end
      { "directory" => row.fetch("directory"), "coverage" => coverage,
        "issues" => row.fetch("issues").map(&:humanize), "unverified_fields" => Array(row["unverified_fields"]),
        "source_path" => source_snapshot_path(snapshot, anchor: "directory-#{row.fetch('directory')}") }
    end

    def fix_entry(entry)
      baseline = entry.baseline
      data = { "directory" => entry.directory, "issue" => entry.issue.humanize,
        "priority" => CitationChecklist::PRIORITIES.fetch(entry.priority), "status" => entry.status_label,
        "action" => CitationChecklist::ACTIONS.fetch(entry.issue), "date" => baseline.observed_on.iso8601,
        "source_path" => source_snapshot_path(baseline, anchor: "directory-#{entry.directory}") }
      data["marked_on"] = local_date(entry.mark.created_at) if entry.mark
      if entry.followup
        data["followup"] = { "label" => entry.followup_label, "date" => entry.followup.observed_on.iso8601,
          "source_path" => source_snapshot_path(entry.followup, anchor: entry.followup_anchor) }
      end
      data
    end

    def local_date(time)
      time.in_time_zone(@site.time_zone).to_date.iso8601
    end
  end
end
