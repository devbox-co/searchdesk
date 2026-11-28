module SeoWorkflows
  module ReviewSentiment
    THEMES = {
      "staff_service" => ["Staff and service", /\b(?:staff|team|reception(?:ist)?|service|customer care)\b/i],
      "booking" => ["Booking and availability", /\b(?:book(?:ing|ed)?|schedule[ds]?|appointments?|availability|reschedul\w*)\b/i],
      "communication" => ["Communication", /\b(?:communicat\w*|respond\w*|repl(?:y|ied|ies)|calls?|explain\w*|questions?)\b/i],
      "wait_time" => ["Waiting and punctuality", /\b(?:wait\w*|delays?|punctual\w*|on time|late)\b/i],
      "value" => ["Price and value", /\b(?:pric\w*|costs?|charges?|value|fees?|refund\w*)\b/i],
      "premises" => ["Premises and cleanliness", /\b(?:premises|facilit\w*|rooms?|parking|location|clean\w*|hygiene)\b/i],
      "quality" => ["Quality and results", /\b(?:quality|results?|outcomes?|workmanship)\b/i]
    }.freeze
    POSITIVE = /\b(?:amazing|excellent|fantastic|brilliant|great|good|friendly|helpful|professional|kind|caring|easy|quick|prompt|fair|affordable|recommend\w*|happy|pleased|impressed|clean|clear|on time|well explained|worth it)\b/i
    NEGATIVE = /\b(?:poor|bad|terrible|rude|unhelpful|unprofessional|difficult|impossible|slow|expensive|overpriced|unfair|overcharged|disappoint\w*|unhappy|dirty|unclear|late|long wait|waste of money|no response)\b/i
    CUES = Regexp.union(POSITIVE, NEGATIVE)
    NEGATION = /\b(?:not|never|no|\w+n['’]t)(?:\s+\w+){0,2}\s*\z/i
    CLASSES = %w[positive negative mixed unclassified].freeze
    MAX_CHARACTERS = 2_000
    MIN_THEME_REVIEWS = 2

    # Classify in memory. The receipt retains only counts and allowlisted theme keys.
    def self.summarize(bodies)
      counts = CLASSES.index_with(0)
      themes = {}
      bodies.each do |body|
        next unless body.is_a?(String) && body.present?

        signals = []
        mentions = []
        body.first(MAX_CHARACTERS).split(/[.!?;\n]+|\b(?:but|however|although)\b/i).each do |clause|
          signs = clause.to_enum(:scan, CUES).map do
            match = Regexp.last_match
            positive = POSITIVE.match?(match[0])
            positive = !positive if NEGATION.match?(match.pre_match)
            positive ? "positive" : "negative"
          end.uniq
          signals.concat(signs)
          next unless signs.one?

          THEMES.each do |key, (_, pattern)|
            mentions << [key, signs.first] if pattern.match?(clause)
          end
        end
        polarity = signals.empty? ? "unclassified" : (signals.uniq.one? ? signals.first : "mixed")
        counts[polarity] += 1
        mentions.uniq.each do |key, sign|
          themes[key] ||= {}
          themes[key][sign] = themes[key].fetch(sign, 0) + 1
        end
      end
      counts.merge("written_reviews" => counts.values.sum, "themes" => themes)
    end

    def self.recurring_themes(weeks, sign)
      THEMES.filter_map do |key, (label, _)|
        count = weeks.sum { |week| week.dig("review_sentiment", "themes", key, sign).to_i }
        [label, count] if count >= MIN_THEME_REVIEWS
      end.sort_by { |label, count| [-count, label] }
    end
  end
end
