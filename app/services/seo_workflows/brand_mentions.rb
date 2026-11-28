module SeoWorkflows
  module BrandMentions
    class InvalidAliases < StandardError; end

    MAX_ALIASES = 10
    MAX_ALIAS_LENGTH = 80
    MAX_TEXT_BYTES = 65_536
    VERSION = 1
    LABELS = {
      "mentioned" => "mentioned",
      "not_mentioned" => "not mentioned",
      "aliases_missing" => "unavailable (no aliases configured when sampled)",
      "text_unavailable" => "unavailable (answer text missing or incomplete)"
    }.freeze

    def self.aliases(site)
      settings = site.m5_brand_aliases
      settings.fetch("aliases", []) if settings["host"] == site.host
    end

    def self.parse(value)
      unless value.is_a?(String) && value.bytesize <= MAX_ALIASES * (MAX_ALIAS_LENGTH * 4 + 2)
        raise InvalidAliases, "Enter up to #{MAX_ALIASES} public names, one per line."
      end

      names = value.split(/\r\n|\n|\r/).map(&:strip).reject(&:empty?)
      if names.size > MAX_ALIASES || names.any? { |name| !valid_alias?(name) }
        raise InvalidAliases, "Enter up to #{MAX_ALIASES} public names, one per line, 2 to #{MAX_ALIAS_LENGTH} characters each. Use names without links or contact details."
      end

      names.uniq { |name| normalize(name) }
    end

    def self.score_llm(aliases:, sections:, result:)
      text = sections.select { |section| section.is_a?(Hash) && section["type"] == "text" && section["role"].in?([nil, "assistant"]) }
      complete = text.all? { |section| section["text"].is_a?(String) && section["text"].present? } &&
        result["output_tokens"].to_i < Tracking::DataForSeo::AI_SAMPLE_OUTPUT_TOKENS &&
        !%w[length max_tokens max_output_tokens].include?(result["finish_reason"].to_s.downcase)
      score(aliases, text.map { |section| section["text"] }, complete: complete)
    end

    def self.score_google(aliases:, result:, coverage:)
      overview = result.fetch("items").find { |item| item["type"] == "ai_overview" && item["page"] == 1 }
      nodes = Array(overview&.fetch("items", nil))
      if coverage != "provider_payload" || nodes.empty?
        return score(aliases, [], complete: false)
      end

      parts = nodes.grep(Hash).flat_map { |node| overview_text(node) }
      known = nodes.all? do |node|
        node.is_a?(Hash) && (node["type"] == "ai_overview_video_element" || overview_text(node).any?)
      end
      score(aliases, parts, complete: known)
    end

    def self.status_text(snapshot)
      metrics = snapshot&.metrics || {}
      state = metrics.dig("brand_mention", "status")
      label = if metrics["status"] != "captured"
        "unavailable (no captured answer)"
      else
        LABELS.fetch(state, "unavailable (mention data was not recorded)")
      end
      "Brand mention: #{label}."
    end

    def self.score(aliases, parts, complete:)
      names = Array(aliases).map { |name| normalize(name) }.uniq.sort
      return { "version" => VERSION, "status" => "aliases_missing" } if names.empty?

      text = parts.grep(String).reject(&:blank?)
      bounded = text.sum(&:bytesize) <= MAX_TEXT_BYTES
      answers = bounded ? text.map { |part| normalize(answer_body(part)) }.reject(&:empty?) : []
      match = answers.any? { |answer| names.any? { |name| " #{answer} ".include?(" #{name} ") } }
      status = if match
        "mentioned"
      elsif complete && answers.any?
        "not_mentioned"
      else
        "text_unavailable"
      end
      { "version" => VERSION, "status" => status, "aliases_digest" => Digest::SHA256.hexdigest(names.to_json) }
    end

    def self.valid_alias?(name)
      name.length.between?(2, MAX_ALIAS_LENGTH) && normalize(name).delete(" ").length >= 2 &&
        !name.match?(/[<>@[:cntrl:]]|:\/\/|\bwww\.|\p{Alnum}\.\p{Alpha}{2,}\b/i)
    end

    def self.normalize(text)
      text.unicode_normalize(:nfkc).downcase(:fold).gsub(/[^\p{L}\p{M}\p{N}]+/, " ").strip
    end

    def self.answer_body(text)
      text.split(/^\s*\#{0,6}\s*\*{0,2}(?:sources|references|citations)\*{0,2}\s*(?::[^\n]*)?$/i, 2).first.to_s
        .gsub(/^\s*\[[^\]\n]+\]:[^\n]*/, " ")
        .gsub(/!\[[^\]\n]*\]\([^\n)]*\)/, " ")
        .gsub(/\]\(https?:\/\/[^\n)]*\)/i, "]")
        .gsub(%r{(?:https?://|www\.)[^\s<>()\]]+}i, " ")
        .gsub(/\b[\w.-]+@[\w.-]+\.[a-z]{2,}\b/i, " ")
        .gsub(/\b(?:[a-z0-9][a-z0-9-]*\.)+[a-z]{2,63}\b/i, " ")
    end

    def self.overview_text(node)
      case node["type"]
      when "ai_overview_element"
        [node["title"], node["markdown"].presence || node["text"]].grep(String).reject(&:blank?)
      when "ai_overview_table_element"
        table = node["table"]
        [node["markdown"].presence || (table.is_a?(Hash) ? table.values_at("table_header", "table_content") : nil)]
          .flatten.grep(String).reject(&:blank?)
      when "ai_overview_expanded_element"
        components = Array(node["components"]).grep(Hash).select { |component| component["type"] == "ai_overview_expanded_component" }
        ([node["title"], node["text"]] + components.flat_map { |component| [component["title"], component["markdown"].presence || component["text"]] })
          .grep(String).reject(&:blank?)
      else
        []
      end
    end

    private_class_method :score, :valid_alias?, :normalize, :answer_body, :overview_text
  end
end
