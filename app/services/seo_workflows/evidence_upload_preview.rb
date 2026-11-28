module SeoWorkflows
  class EvidenceUploadPreview
    class Invalid < StandardError; end

    def initialize(purpose:, scope:)
      @purpose = purpose
      @scope = scope
    end

    def issue(reading)
      encryptor.encrypt_and_sign({ "scope" => @scope, "reading" => reading }, purpose: @purpose, expires_in: 20.minutes)
    end

    def read(token, max_bytes:)
      data = encryptor.decrypt_and_verify(token, purpose: @purpose) if token.is_a?(String) && token.bytesize <= max_bytes
      unless data && data.fetch("scope") == @scope
        raise Invalid, "The preview expired or the selected workspace changed. Upload the file again."
      end

      data.fetch("reading")
    rescue ActiveSupport::MessageEncryptor::InvalidMessage
      raise Invalid, "The preview is invalid. Upload the file again."
    end

    private

    def encryptor
      cipher = "aes-256-gcm"
      secret = Rails.application.key_generator.generate_key(@purpose, ActiveSupport::MessageEncryptor.key_len(cipher))
      ActiveSupport::MessageEncryptor.new(secret, cipher: cipher, serializer: JSON)
    end
  end
end
