module LocalSeoData
  module ProspectCitations
    class Unavailable < StandardError; end

    def self.enabled?(site)
      ProspectAudit.provider_enabled?(site) &&
        ENV["LOCALSEODATA_ALLOWED_TASKS"].to_s.split(",").map(&:strip).include?("P1_CITATIONS")
    end

    def self.request!(audit:, owner:, address:, phone:, dataforseo_scope: nil)
      audit.site.with_lock do
        audit.with_lock do
          enabled = if dataforseo_scope
            Tracking::ProspectSearch.settings(audit.site) == dataforseo_scope && Tracking::ProspectSearch.plain_query?(audit.business_name)
          else
            enabled?(audit.site)
          end
          unless enabled && audit.site_host == audit.site.host &&
              audit.site.workspace.memberships.exists?(user: owner, role: "owner")
            raise Unavailable, "Directory checks are unavailable for this site."
          end
          return audit unless audit.citation_status == "off"

          input = Citations.input(name: audit.business_name, address: address, phone: phone, host: audit.target_host)
          raise Unavailable, "Enter the prospect’s full public street address and business phone number." unless input

          today = Time.current.in_time_zone(audit.site.time_zone).to_date
          if audit.site.prospect_audits.exists?(site_host: audit.site_host, citation_requested_on: today)
            raise Unavailable, "This site has already reserved a prospect directory check today."
          end

          provider = dataforseo_scope ? "dataforseo" : "local_seo_data"
          scopes = audit.dataforseo_scopes.merge("citations" => dataforseo_scope).compact
          audit.update!(citation_status: "queued", citation_provider: provider, dataforseo_scopes: scopes, citation_inputs: input.slice(:address, :phone).stringify_keys,
            citation_requested_by: owner, citation_requested_on: today)
          audit
        end
      end
    end

    def self.claim(audit)
      audit.with_lock do
        next unless audit.citation_status == "queued" && audit.citation_provider == "local_seo_data"

        site = audit.site.reload
        today = Time.current.in_time_zone(site.time_zone).to_date
        if enabled?(site) && site.host == audit.site_host && audit.citation_requested_on == today &&
            site.workspace.memberships.exists?(user_id: audit.citation_requested_by_id, role: "owner")
          details = audit.citation_inputs
          payload = Citations.input(name: audit.business_name, address: details["address"], phone: details["phone"], host: audit.target_host)
        end
        if payload
          audit.update!(citation_status: "submitting", citation_started_at: Time.current, citation_inputs: nil)
          payload
        else
          audit.update!(citation_status: "failed", citation_inputs: nil)
          nil
        end
      end
    end
  end
end
