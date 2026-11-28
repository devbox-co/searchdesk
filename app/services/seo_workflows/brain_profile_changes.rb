module SeoWorkflows
  class BrainProfileChanges
    include Rails.application.routes.url_helpers

    LIMIT = 30
    READING_PATH = %r{\A/source_snapshots/([1-9]\d*)\z}
    APPROVAL_PATH = %r{\A/seo_workflows/profile_edits/([1-9]\d*)\z}
    PROVIDERS = [LocalSeoData::Collection::PROVIDER, LocalSeoData::DataForSeoCollection::PROVIDER].freeze
    IMPORT_LABELS = LocalSeoData::BusinessProfile::LABELS.slice("name", "website", "hours")
      .merge("category" => "Category", "services" => "Services").freeze

    def initialize(site, as_of:)
      @site, @as_of = site, as_of
    end

    def build
      reports = @site.seo_workflow_runs.where(site_host: @site.host, template_key: "M3", status: "complete",
        run_key: "", period_on: (..@as_of)).order(period_on: :desc).limit(LIMIT)
      rows = reports.flat_map(&:result)
      reading_ids = rows.flat_map { |row| row.values_at("path", "baseline_path") }
        .filter_map { |path| READING_PATH.match(path.to_s)&.[](1) }.uniq
      approval_ids = rows.filter_map { |row| APPROVAL_PATH.match(row["approval_path"].to_s)&.[](1) }.uniq
      @readings = @site.source_snapshots.where(id: reading_ids, observed_on: (..@as_of))
        .where("metrics->>'host' = ?", @site.host).index_by { |reading| reading.id.to_s }
      @approvals = @site.business_profile_edit_approvals.where(id: approval_ids, site_host: @site.host)
        .index_by { |approval| approval.id.to_s }

      reports.filter_map do |report|
        comparisons = report.result.group_by { |row| row.values_at("path", "baseline_path") }
          .filter_map { |(current_path, prior_path), records| comparison(current_path, prior_path, records) }
        next if comparisons.empty?

        { "period_on" => report.period_on.iso8601, "report_path" => seo_workflow_path(report),
          "comparisons" => comparisons }
      end
    end

    private

    def comparison(current_path, prior_path, rows)
      current = reading(current_path)
      return unless current

      prior = reading(prior_path)
      prior = nil unless comparable_reading?(current, prior)
      imported = current.provider == EvidenceImport::PROVIDER
      labels = imported ? IMPORT_LABELS : LocalSeoData::BusinessProfile::LABELS
      before = fields(prior, imported)
      after = fields(current, imported)
      covered = labels.keys & before.keys & after.keys
      changes = covered.filter_map do |field|
        next if before[field] == after[field]

        edit = unless imported || current.metrics["sandbox"]
          approval_for(rows, current, field, before[field], after[field])
        end
        status = if imported
          "Approval matching unavailable for imported readings"
        elsif current.metrics["sandbox"]
          "Sandbox comparison"
        elsif edit
          "Matches an approved edit"
        else
          "No matching approval. Review this change"
        end
        { "field" => labels.fetch(field),
          "change" => imported ? "changed" : ProfileMonitor.change_status(before[field], after[field]),
          "approval_status" => status, "approval_path" => (profile_edit_seo_workflows_path(approval_id: edit.id) if edit) }.compact
      end

      provider = if imported
        "Authorised Business Profile import"
      elsif current.metrics["sandbox"]
        "#{current.provider} · sandbox sample"
      else
        "#{current.provider} · verified Business Profile"
      end
      { "provider" => provider, "current" => receipt(current), "previous" => (receipt(prior) if prior),
        "prior_unavailable" => prior_path.present? && prior.nil?, "compared_fields" => covered.size,
        "gaps" => gaps(labels, prior, before, after), "changes" => changes }.compact
    end

    def reading(path)
      id = READING_PATH.match(path.to_s)&.[](1)
      receipt = @readings[id]
      return unless receipt

      data = receipt.metrics
      if (PROVIDERS.include?(receipt.provider) && data["kind"] == "gbp_monitor" && data["state"] == "captured" && data["fields"].is_a?(Hash)) ||
          (receipt.provider == EvidenceImport::PROVIDER && data["kind"] == "profile_fields" && data["records"].is_a?(Array))
        receipt
      end
    end

    def comparable_reading?(current, prior)
      return false unless prior && current.provider == prior.provider && prior.observed_on < current.observed_on
      return true if current.provider == EvidenceImport::PROVIDER

      scope = current.metrics["scope_digest"]
      scope.present? && scope == prior.metrics["scope_digest"] && current.metrics["sandbox"] == prior.metrics["sandbox"]
    end

    def fields(reading, imported)
      return {} unless reading

      if imported
        reading.metrics.fetch("records").index_by { |record| record.fetch("field") }
      else
        reading.metrics.fetch("fields")
      end
    end

    def gaps(labels, prior, before, after)
      labels.filter_map do |field, label|
        next if before.key?(field) && after.key?(field)

        reason = if !prior
          after.key?(field) ? "No comparable prior reading" : "Not covered by the current reading"
        elsif !before.key?(field) && !after.key?(field)
          "Not covered by either reading"
        elsif !before.key?(field)
          "Not covered by the prior reading"
        else
          "Not covered by the current reading"
        end
        { "field" => label, "reason" => reason }
      end
    end

    def approval_for(rows, current, field, before, after)
      rows.filter_map { |row| @approvals[APPROVAL_PATH.match(row["approval_path"].to_s)&.[](1)] }.find do |approval|
        approval.field == field && approval.provider == current.provider &&
          approval.scope_digest == current.metrics["scope_digest"] &&
          approval.before_digest == before["digest"] && approval.expected_digest == after["digest"]
      end
    end

    def receipt(reading)
      { "date" => reading.observed_on.iso8601, "source_path" => source_snapshot_path(reading) }
    end
  end
end
