module SeoWorkflows
  class ProspectAiVisibility
    PROVIDER = "DataForSEO prospect AI responses"
    PURPOSE = "p1-prospect-ai-visibility"
    Preview = Data.define(:fields, :token, :blocked_reason)

    def initialize(audit)
      @audit = audit
      @site = audit.site
    end

    def samples
      @site.source_snapshots.where(provider: PROVIDER)
        .where("metrics->>'audit_id' = ? AND metrics->>'host' = ? AND metrics->>'citation_host' = ?",
          @audit.id.to_s, @audit.site_host, @audit.target_host).order(:created_at, :id)
    end

    def engines
      Array(AiVisibilitySample.provider_settings(@site)&.fetch(:engines)) - samples.map { |sample| sample.metrics["engine"] }
    end

    def question
      if (sample = samples.first)
        self.class.question_for(sample)
      elsif Tracking::ResultUrl.host_matches?(@site.host, @audit.target_host)
        AiVisibilitySample.web_settings(@site)&.fetch(:prompt)
      end
    end

    def preview!(owner:, engine:, question:)
      @site.with_lock do
        fields = approved_fields!(owner.id, engine, question)
        return if attach_existing(fields, question)

        fields = fields.merge("prompt" => question)
        if AiVisibilitySample.reserved_for_day?(@site, engine, Time.current.utc.to_date)
          return Preview.new(fields, nil, AiVisibilitySample::DAILY_RESERVATION_MESSAGE)
        end

        token = verifier.generate(fields, purpose: PURPOSE, expires_in: 15.minutes)
        Preview.new(fields, token, nil)
      end
    end

    def request!(owner:, token:)
      approval = verifier.verified(token.to_s, purpose: PURPOSE)
      unless approval
        raise AiVisibilitySample::Unavailable, "Review the current sample preview before approving a billable task."
      end

      snapshot = @site.with_lock do
        engine, question = approval.values_at("engine", "prompt")
        fields = approved_fields!(owner.id, engine, question)
        unless fields == approval.except("prompt")
          raise AiVisibilitySample::Unavailable, "The approved sample changed. Review the preview again."
        end
        reused = attach_existing(fields, question)
        return reused if reused

        AiVisibilitySample.reserve_prospect(site: @site, owner_id: owner.id, engine: engine, country: fields.fetch("country"),
          prompt: question, attributes: fields.merge("question_ciphertext" => self.class.encrypt_question(question)))
      end
      AiVisibilitySample.enqueue!(snapshot, owner.id)
    end

    def self.claim(snapshot, owner_id)
      snapshot.with_lock do
        metrics = snapshot.metrics
        next unless metrics["status"] == "queued"

        site = snapshot.site
        settings = AiVisibilitySample.provider_settings(site)
        engine, country = metrics.values_at("engine", "country")
        question = question_for(snapshot)
        allowed = settings && settings.fetch(:country) == country && settings.fetch(:engines).include?(engine) &&
          metrics["owner_id"] == owner_id && site.host == metrics["host"] &&
          site.workspace.memberships.exists?(user_id: owner_id, role: "owner") &&
          site.prospect_audits.exists?(id: metrics["audit_id"], site_host: site.host, target_host: metrics["citation_host"]) &&
          AiVisibilitySample::MODELS[engine] == metrics["model"] && snapshot.created_at.utc.to_date == Time.current.utc.to_date &&
          usable_question?(engine, country, question) && Digest::SHA256.hexdigest(question) == metrics["prompt_digest"] &&
          (engine != AiVisibilitySample::GOOGLE || settings.fetch(:location) == metrics.slice("location_code", "location"))
        snapshot.update!(metrics: metrics.merge("status" => allowed ? "collecting" : "cancelled"))
        { country: country, prompt: question } if allowed
      end
    end

    def self.recover!(now:)
      receipt_scope = SourceSnapshot.where(provider: PROVIDER)
      receipt_scope.where(updated_at: ..(now - 10.minutes)).where("metrics->>'status' = 'collecting'")
        .update_all(["metrics = jsonb_set(metrics, '{status}', to_jsonb(?::text)), updated_at = ?", "unconfirmed", now])
      receipt_scope.where(updated_at: ..(now - 5.minutes)).where("metrics->>'status' = 'queued'").find_each do |snapshot|
        owner_id = snapshot.with_lock do
          next unless snapshot.metrics["status"] == "queued" && snapshot.updated_at <= now - 5.minutes
          if snapshot.created_at.utc.to_date != now.utc.to_date
            snapshot.update!(metrics: snapshot.metrics.merge("status" => "cancelled"))
            next
          end
          snapshot.touch
          snapshot.metrics.fetch("owner_id")
        end
        AiVisibilitySample.enqueue!(snapshot, owner_id) if owner_id
      rescue AiVisibilitySample::Unavailable
        next
      end
    end

    def self.question_for(sample)
      ActiveRecord::Encryption.encryptor.decrypt(sample.metrics.fetch("question_ciphertext"))
    rescue ActiveRecord::Encryption::Errors::Decryption, KeyError
      nil
    end

    def self.encrypt_question(question)
      ActiveRecord::Encryption.encryptor.encrypt(question)
    end

    def self.usable_question?(engine, country, question)
      question.is_a?(String) && AiVisibilitySample.valid_input?(country, question) &&
        !question.match?(/[<>]|[\w.+-]+@[\w.-]+\.[a-z]{2,}/i) &&
        (engine != AiVisibilitySample::GOOGLE || !AiVisibilitySample.premium_query?(question))
    end

    private

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end

    def approved_fields!(owner_id, engine, question)
      settings = AiVisibilitySample.provider_settings(@site)
      unless settings && @audit.site_host == @site.host && settings.fetch(:engines).include?(engine) &&
          @site.workspace.memberships.exists?(user_id: owner_id, role: "owner")
        raise AiVisibilitySample::Unavailable, "Choose an engine enabled for this site. Google requires a verified ranking market."
      end
      country = settings.fetch(:country)
      unless self.class.usable_question?(engine, country, question)
        raise AiVisibilitySample::Unavailable, "Enter a public search question up to 488 characters. Google search operators that add charges are excluded."
      end
      if samples.any? { |sample| sample.metrics["engine"] == engine || self.class.question_for(sample) != question }
        raise AiVisibilitySample::Unavailable, "Use the saved question and choose an engine without an existing sample in this audit."
      end

      fields = { "audit_id" => @audit.id, "owner_id" => owner_id, "engine" => engine, "country" => country,
        "host" => @site.host, "citation_host" => @audit.target_host, "model" => AiVisibilitySample::MODELS.fetch(engine),
        "prompt_digest" => Digest::SHA256.hexdigest(question) }
      fields.merge!(settings.fetch(:location)) if engine == AiVisibilitySample::GOOGLE
      fields
    end

    def attach_existing(fields, question)
      return unless Tracking::ResultUrl.host_matches?(@site.host, @audit.target_host)

      original = @site.source_snapshots.where(provider: AiVisibilitySample::PROVIDER,
        observed_on: (today - 31)..today).where(<<~SQL.squish, *fields.values_at("host", "engine", "country", "prompt_digest"))
        metrics->>'status' = 'captured' AND metrics->>'host' = ? AND metrics->>'engine' = ?
        AND metrics->>'country' = ? AND metrics->>'prompt_digest' = ?
      SQL
      original = original.order(observed_on: :desc, id: :desc).find do |sample|
        Tracking::DataForSeo.ai_model_matches?(fields["engine"], fields["model"], sample.metrics["model"]) &&
          (fields["engine"] != AiVisibilitySample::GOOGLE || sample.metrics.slice("location", "location_code") == fields.slice("location", "location_code"))
      end
      return unless original

      receipt = fields.except("owner_id").merge(original.metrics.slice("status", "model", "site_cited", "citation_count", "overview_coverage"),
        "reused_snapshot_id" => original.id, "question_ciphertext" => self.class.encrypt_question(question))
      @site.source_snapshots.create!(provider: PROVIDER, external_id: "p1-#{@audit.id}-#{fields.fetch('engine')}-reused",
        observed_on: original.observed_on, title: original.title, scope: "Reused exact M5 citation evidence for a private prospect audit.",
        metrics: receipt)
    end

    def today
      Time.current.in_time_zone(@site.time_zone).to_date
    end
  end
end
