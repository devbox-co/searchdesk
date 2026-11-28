module SeoWorkflows
  class AiVisibilityCycle
    include Rails.application.routes.url_helpers

    PROVIDER = "Searchdesk AI visibility monitoring"
    GAPS = {
      "missed" => "Scheduled collection date missed",
      "reserved" => "An attempt was already reserved for this engine",
      "budget" => "DataForSEO task limit reached",
      "configuration" => "Approved configuration unavailable"
    }.freeze

    def self.scope(site)
      site.source_snapshots.where(provider: PROVIDER).where("metrics->>'host' = ?", site.host)
    end

    def self.report_rows(site, day)
      cycle = scope(site).where(observed_on: day + 1).find_by("metrics->>'status' = 'complete'")
      return [] unless cycle

      summary = { "source" => "Monthly citation check", "text" => "Scheduled collection date #{cycle.observed_on} (UTC).",
        "path" => Rails.application.routes.url_helpers.source_snapshot_path(cycle) }
      [summary, *new(cycle).rows]
    end

    def self.start!(schedule, settings, missed:)
      site = schedule.site
      due = schedule.next_due_on
      engines = AiVisibilitySample::MODELS.keys & settings.fetch(:engines)
      cycle = scope(site).create_or_find_by!(external_id: "m5-cycle-#{due}") do |record|
        record.assign_attributes(title: "M5 scheduled AI visibility", observed_on: due,
          scope: "Scheduled check for the prior M5 reporting month using the approved public question and market.",
          metrics: { "host" => site.host, "period_on" => (due - 1).iso8601,
            "settings_revision" => settings.fetch(:revision), "sample_revision" => settings.fetch(:sample_revision),
            "engines" => engines, "status" => "pending" })
      end
      return cycle unless cycle.previously_new_record?

      samples = {}
      gaps = {}
      engines.each do |engine|
        if missed
          gaps[engine] = "missed"
          next
        end
        begin
          sample = AiVisibilitySample.reserve_scheduled(schedule, cycle, engine, settings)
          samples[engine] = sample.id
        rescue AiVisibilitySample::AlreadyReserved
          gaps[engine] = "reserved"
        rescue AiVisibilitySample::BudgetExceeded
          gaps[engine] = "budget"
        rescue AiVisibilitySample::Unavailable
          gaps[engine] = "configuration"
        end
      end
      cycle.update!(metrics: cycle.metrics.merge("samples" => samples, "gaps" => gaps))
      cycle
    end

    def initialize(cycle)
      @cycle = cycle
      @site = cycle.site
    end

    def advance!(now:)
      @cycle.with_lock do
        next unless @cycle.metrics["status"] == "pending"

        pending = false
        samples.each_value do |sample|
          case sample.metrics["status"]
          when "queued"
            if sample.created_at.utc.to_date == now.utc.to_date
              enqueue(sample)
              pending = true
            end
          when "collecting"
            pending ||= sample.updated_at > now - 10.minutes
          end
        end
        next if pending

        @cycle.update!(metrics: @cycle.metrics.merge("status" => "complete"))
        period = Date.iso8601(@cycle.metrics.fetch("period_on"))
        run = SeoWorkflowRun.generate!(site: @site, template: Catalogue.fetch("M5"), day: period, now: now)
        run.refresh_ai_visibility_report!(now: now)
      end
    end

    def rows
      previous = self.class.scope(@site).where(observed_on: @cycle.observed_on.prev_month)
        .where("metrics->>'status' = 'complete'").first
      comparable_configuration = previous && sample_revision(previous) == sample_revision(@cycle)
      current_samples = samples
      previous_samples = comparable_configuration ? self.class.new(previous).samples : {}
      engines = @cycle.metrics.fetch("engines", AiVisibilitySample::CORE_ENGINES)
      engines.map do |engine|
        sample = current_samples[engine]
        baseline = previous_samples[engine]
        available = AiVisibilitySample.measured?(sample)
        prior_measured = AiVisibilitySample.measured?(baseline)
        model_matches = prior_measured && sample && sample.metrics["model"] == baseline.metrics["model"]
        result = if !available
          reason = sample ? AiVisibilitySample.status_text(sample) : GAPS[@cycle.metrics.fetch("gaps", {})[engine]]
          "Coverage gap. #{reason || 'No saved engine response.'}"
        elsif !previous
          "#{AiVisibilitySample.status_text(sample)} First scheduled reading."
        elsif !comparable_configuration || (prior_measured && !model_matches)
          "#{AiVisibilitySample.status_text(sample)} The question, market or model changed since the prior cycle."
        elsif !prior_measured
          "#{AiVisibilitySample.status_text(sample)} Prior cycle has a coverage gap."
        else
          comparison_text(baseline, sample)
        end
        dropped = available && model_matches && baseline.metrics["site_cited"] && !sample.metrics["site_cited"]
        row = { "source" => "#{AiVisibilitySample::LABELS.fetch(engine)} · Scheduled citations",
          "text" => "#{result} #{BrandMentions.status_text(sample)}",
          "path" => source_snapshot_path(sample || @cycle), "attention" => !!dropped, "citation_drop" => !!dropped }
        row["baseline_path"] = source_snapshot_path(baseline) if baseline
        row
      end
    end

    def samples
      ids = @cycle.metrics.fetch("samples", {})
      records = @site.source_snapshots.where(provider: AiVisibilitySample::PROVIDER, id: ids.values)
        .where("metrics->>'host' = ? AND metrics->>'cycle_id' = ?", @site.host, @cycle.id.to_s).index_by(&:id)
      ids.filter_map do |engine, id|
        record = records[id]
        [engine, record] if record && record.metrics["engine"] == engine
      end.to_h
    end

    private

    def sample_revision(cycle)
      cycle.metrics.fetch("sample_revision", cycle.metrics["settings_revision"])
    end

    def enqueue(sample)
      SeoAiVisibilitySampleJob.perform_later(sample.id, sample.metrics.fetch("schedule_owner_id"))
    rescue ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError
      # A reservation stays in place. The next check may requeue it until midnight.
      nil
    end

    def comparison_text(baseline, sample)
      before = baseline.metrics.fetch("site_cited")
      after = sample.metrics.fetch("site_cited")
      if before && !after
        "Citation dropped. The previous comparable response cited this site and the current response cited other sources."
      else
        "#{AiVisibilitySample.status_text(sample)} Prior comparable response cited this site: #{before ? 'yes' : 'no'}."
      end
    end
  end
end
