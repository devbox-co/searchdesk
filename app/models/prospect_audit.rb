class ProspectAudit < ApplicationRecord
  DAILY_LIMIT = 3
  WEBSITE_STATES = %w[queued running complete partial failed].freeze
  PROVIDER_STATES = %w[off queued submitting pending complete failed unconfirmed].freeze

  belongs_to :site
  belongs_to :requested_by, class_name: "User", optional: true
  belongs_to :citation_requested_by, class_name: "User", optional: true
  serialize :citation_inputs, coder: JSON, type: Hash
  encrypts :citation_inputs
  validates :citation_status, inclusion: { in: %w[off queued submitting complete failed unconfirmed] }
  validates :target_host, format: { with: Site::HOST_FORMAT }
  validates :business_name, :market, :keyword, presence: true, length: { maximum: 120 },
    format: { without: /[<>[:cntrl:]]|[\w.+-]+@[\w.-]+\.[a-z]{2,}/i }
  validates :website_status, inclusion: { in: WEBSITE_STATES }
  validates :provider_status, inclusion: { in: PROVIDER_STATES }
  validate :paid_provider_enabled, on: :create

  normalizes :target_host, with: ->(value) { Site.normalize_hostname(value) }
  normalizes :business_name, :market, :keyword, with: ->(value) { value.strip }
  self.filter_attributes += %i[provider_job_id citation_inputs]

  def self.request_for(site:, user:, attributes:, provider:, dataforseo_scope: nil)
    now = Time.current
    day = now.in_time_zone(site.time_zone).to_date
    site.with_lock do
      daily = site.prospect_audits.where(site_host: site.host, requested_on: day)
      lookup = dataforseo_scope ? "dataforseo" : "local_seo_data"
      audit = daily.build(attributes.merge(requested_by: user, provider_status: provider ? "queued" : "off", lookup_provider: lookup))
      audit.dataforseo_scopes = { "lookup" => dataforseo_scope } if dataforseo_scope
      identity = audit.slice(:target_host, :business_name, :market, :keyword)
      existing = daily.find_by(identity)
      if existing
        if provider && existing.provider_status == "off"
          unless audit.lookup_enabled? && !daily.where.not(provider_status: "off").exists?
            audit.errors.add(:base, "Provider collection is unavailable or already reserved for this site today.")
            return audit
          end
          scopes = existing.dataforseo_scopes.merge(audit.dataforseo_scopes)
          existing.update!(provider_status: "queued", lookup_provider: lookup, dataforseo_scopes: scopes, requested_by: user)
        end
        return existing
      end

      if daily.count >= DAILY_LIMIT
        audit.errors.add(:base, "This site has reached its daily limit of #{DAILY_LIMIT} prospect audits.")
      elsif provider && daily.where.not(provider_status: "off").exists?
        audit.errors.add(:base, "This site has already reserved its provider lookup for today.")
      else
        audit.save!
      end
      audit
    end
  end

  def authorised?
    site.host == site_host && Membership.exists?(workspace_id: site.workspace_id, user_id: requested_by_id, role: "owner")
  end

  def self.provider_enabled?(site)
    ENV["LOCALSEODATA_API_KEY"].present? && ENV["LOCALSEODATA_SITE_ID"] == site.id.to_s &&
      ENV["LOCALSEODATA_SITE_HOST"] == site.host &&
      ENV["LOCALSEODATA_ALLOWED_TASKS"].to_s.split(",").map(&:strip).include?("P1")
  end

  def lookup_enabled?
    if lookup_provider == "dataforseo"
      scope = Tracking::ProspectSearch.settings(site)
      scope.present? && scope == dataforseo_scopes["lookup"] && Tracking::ProspectSearch.plain_query?(keyword)
    else
      self.class.provider_enabled?(site)
    end
  end

  private

  def paid_provider_enabled
    if provider_status == "queued" && !lookup_enabled?
      errors.add(:base, "Provider collection is disabled for this site.")
    end
  end
end
