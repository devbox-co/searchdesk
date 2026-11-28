# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :expected_value,
  :passw, :email, :recipient, :webhook, :grant, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  :code, :state, :photo_urls, :action_url, :review_reference, :reply_text, :public_address, :public_phone, :question, :enquiry_definition, :priorities, :services, :answer, :owner_choice_note
]
