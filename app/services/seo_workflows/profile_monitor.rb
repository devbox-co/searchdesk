module SeoWorkflows
  class ProfileMonitor
    include Rails.application.routes.url_helpers

    def initialize(site, day)
      @site, @day = site, day
    end

    def self.change_status(before, after)
      if before.fetch("present") && !after.fetch("present")
        "returned empty"
      elsif !before.fetch("present") && after.fetch("present")
        "now shown"
      else
        "changed"
      end
    end

    def rows
      current = LocalSeoData::Collection.receipt(@site, "M3", @day)
      return [] unless current && current.metrics["host"] == @site.host && current.metrics["state"] == "captured"

      history = BusinessProfileEditApproval.readings(@site).where(provider: current.provider, observed_on: (@day - 30)...@day)
        .where("metrics->>'scope_digest' = ? AND metrics->>'sandbox' = ?",
          current.metrics.fetch("scope_digest"), current.metrics.fetch("sandbox").to_s)
        .order(observed_on: :desc, id: :desc).to_a
      previous = history.first
      fields = current.metrics.fetch("fields")
      before = previous&.metrics&.fetch("fields", {}) || {}
      comparable = fields.keys & before.keys
      changes = comparable.select { |field| fields.fetch(field) != before.fetch(field) }
      text = "Checked #{fields.size} of #{LocalSeoData::BusinessProfile::LABELS.size} monitored fields on #{current.observed_on}."
      if previous && comparable.any?
        text += " Compared #{comparable.size} fields with #{previous.observed_on}."
        text += " No changes observed in comparable fields." if changes.empty?
      elsif previous
        text += " No covered fields overlap the previous reading. This sample establishes a baseline for its covered fields."
      else
        text += " This sample establishes a baseline. A second verified reading is required for comparison."
      end
      output = { "source" => current.metrics["sandbox"] ? "Local SEO Data · profile sandbox" : "#{current.provider} · Business Profile",
        "text" => text, "path" => source_snapshot_path(current),
        "baseline_path" => previous ? source_snapshot_path(previous) : nil }.compact

      return [output] if changes.empty?

      approvals = matching_approvals(current, history, changes, before, fields)
      details = LocalSeoData::BusinessProfile::LABELS.filter_map do |field, label|
        next unless changes.include?(field)

        status = self.class.change_status(before.fetch(field), fields.fetch(field))
        approval = approvals[field]
        finding = if current.metrics["sandbox"]
          "Sandbox comparison."
        elsif approval
          "Matches an approved edit."
        else
          "No matching approval. Review this change."
        end
        change = { "source" => output.fetch("source"), "text" => "#{label} #{status}. #{finding}",
          "path" => source_snapshot_path(current), "baseline_path" => source_snapshot_path(previous),
          "attention" => !approval && !current.metrics["sandbox"] }
        change["approval_path"] = profile_edit_seo_workflows_path(approval_id: approval.id) if approval
        change
      end
      [output, *details]
    end

    private

    def matching_approvals(current, history, changes, before, after)
      return {} if current.metrics["sandbox"]

      captured_at = current.updated_at
      candidates = @site.business_profile_edit_approvals.where(site_host: @site.host, provider: current.provider,
        scope_digest: current.metrics.fetch("scope_digest"), field: changes,
        approved_at: (captured_at - BusinessProfileEditApproval::WINDOW)..captured_at).order(approved_at: :desc, id: :desc)
      candidates.group_by(&:field).transform_values do |approvals|
        approvals.find do |approval|
          field = approval.field
          old_digest = approval.before_digest
          next unless old_digest == before.fetch(field).fetch("digest") && approval.expected_digest == after.fetch(field).fetch("digest")

          # Use the first observed change after approval. A later reversal or
          # repeated transition needs its own approval.
          history.none? do |sample|
            digest = sample.metrics.dig("fields", field, "digest")
            sample.updated_at > approval.approved_at && digest && digest != old_digest
          end
        end
      end
    end
  end
end
