module SeoWorkflows
  class ReviewReply
    class Unavailable < StandardError; end

    RETENTION = 29.days
    MAX_LENGTH = 1_500

    def self.select!(site:, owner:, reference:, grant:, client: GoogleBusiness::Client.new)
      unless site.workspace.memberships.exists?(role: "owner", user: owner)
        raise Unavailable, "A workspace owner must select the review."
      end

      review = read(site: site, reference: reference, grant: grant, client: client)
      raise Unavailable, "Google could not confirm an unanswered review." if review["answered"] || review["updated_at"].blank?

      binding = review.slice("reference", "rating", "updated_at").merge("grant" => grant)
      key = "google-review-#{Digest::SHA256.hexdigest([grant, reference, review["updated_at"]].to_json)}"
      site.with_lock do
        existing = site.seo_workflow_runs.find_by(template_key: "E2", site_host: site.host, run_key: key)
        if existing&.active_review_binding && %w[awaiting_approval approved].include?(existing.effective_status)
          next existing
        end

        existing&.forget_review!
        site.seo_workflow_runs.create!(template_key: "E2", site_host: site.host, run_key: key,
          period_on: Time.current.in_time_zone(site.time_zone).to_date, status: "awaiting_approval",
          review_binding: binding, result: [{ "source" => "Business Profile reply", "text" => "" }])
      end
    end

    def self.context(run, client: GoogleBusiness::Client.new)
      binding = run.active_review_binding
      raise Unavailable, "The review or original Google connection is unavailable." unless binding

      current = read(site: run.site, reference: binding.fetch("reference"), grant: binding.fetch("grant"), client: client)
      unless !current["answered"] && current.slice("reference", "rating", "updated_at") == binding.except("grant")
        raise Unavailable, "This review changed or already received a reply. Open the current review list."
      end

      current
    end

    def self.valid_text?(text)
      text.is_a?(String) && text.present? && text.length <= MAX_LENGTH && !text.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/)
    end

    def self.read(site:, reference:, grant:, client:)
      unless reference.is_a?(String) && GoogleBusiness::Client::REVIEW_ID.match?(reference) && grant.is_a?(String)
        raise Unavailable, "Choose a review from the current Business Profile list."
      end

      connection = site.business_profile_connection
      raise Unavailable, "Connect and verify the Business Profile first." unless connection

      connection.with_lock do
        unless connection.connected? && connection.grant_revision == grant
          raise Unavailable, "The Business Profile connection changed. Open the current review list."
        end

        token = connection.access_token!(client)
        client.profile(token: token, account_id: connection.account_id, location_id: connection.location_id, host: site.host)
        client.review(token: token, parent: connection.parent, review_id: reference)
      end
    rescue GoogleReadOnly::Client::Error, ActiveRecord::RecordNotFound
      raise Unavailable, "Google could not load the selected review."
    end
    private_class_method :read
  end
end
