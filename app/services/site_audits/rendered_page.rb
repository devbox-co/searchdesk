require "base64"
require "socket"
require "timeout"

module SiteAudits
  class RenderedPage
    SOCKET = "/render/browser.sock"
    MAX_MESSAGE = 7.megabytes
    ASSET_LIMIT = 8
    ISSUES = {
      "renderer_unavailable" => "The isolated browser was unavailable.",
      "render_timed_out" => "The page did not settle within the render time limit.",
      "capture_unavailable" => "The browser could not capture the requested document.",
      "blocked_resources" => "Some scripts, styles or data requests could not be loaded.",
      "blocked_navigation" => "The page requested another document during rendering.",
      "script_error" => "JavaScript raised an error.",
      "unreadable_document" => "The browser returned no readable page content."
    }.freeze

    def capture(page)
      count = 0
      Timeout.timeout(18) do
        UNIXSocket.open(SOCKET) do |socket|
          write(socket, payload(page.response, url: page.uri.to_s))
          loop do
            line = socket.gets("\n", MAX_MESSAGE + 1)
            return { "issues" => ["capture_unavailable"] } unless line&.end_with?("\n") && line.bytesize <= MAX_MESSAGE

            message = JSON.parse(line)
            return message.slice("html", "issues") unless message.key?("asset_url")

            count += 1
            asset = yield(message["asset_url"], message["kind"]) if count <= ASSET_LIMIT
            write(socket, "asset" => asset && payload(asset))
            asset = nil
          end
        end
      end
    rescue Timeout::Error
      { "issues" => ["render_timed_out"] }
    rescue SystemCallError, IOError, JSON::ParserError
      { "issues" => ["renderer_unavailable"] }
    end

    private

    def payload(response, **extra)
      content_type = response.content_type
      content_type += "; charset=#{response.body.encoding.name}" unless response.body.encoding == Encoding::BINARY
      headers = response.try(:render_headers) || {}
      { content_type: content_type, body: Base64.strict_encode64(response.body), headers: headers }.merge(extra)
    end

    def write(socket, message)
      socket.write(JSON.generate(message) + "\n")
    end
  end
end
