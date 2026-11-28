require "open3"

module SeoWorkflows
  class BrainRefreshQueue
    class Unavailable < StandardError; end

    UPSTREAM = "/opt/local-seo-brain".freeze
    STATES = { "overdue" => "Overdue", "due" => "Due today", "needs_input" => "Needs evidence review" }.freeze

    def self.build(site, upstream: UPSTREAM)
      as_of = Time.current.in_time_zone(site.time_zone).to_date
      output, _, status = Open3.capture3("python3", "-E", "-s", "-B",
        Rails.root.join("lib/seo_brain/refresh_queue.py").to_s, upstream, as_of.iso8601)
      raise Unavailable unless status.success?

      JSON.parse(output)
    rescue Errno::ENOENT, JSON::ParserError
      raise Unavailable
    end
  end
end
