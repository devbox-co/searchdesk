module GoogleReadOnly
  module DevelopmentAccess
    def self.enabled_for?(site)
      ENV["GOOGLE_OAUTH_TEST_ENABLED"] == "true" &&
        ENV.fetch("GOOGLE_OAUTH_LEGACY_WORKSPACE_IDS", "").split(",").map(&:strip).exclude?(site.workspace_id.to_s)
    end
  end
end
