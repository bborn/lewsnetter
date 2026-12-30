# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  # What a stranger types into a sign-up form.
  :first_name, /\Afields\z/, :notes_2,
  # What a message from Stripe is about: a person's name, address and card. Rails
  # logs the message twice, the second time under "stripe_webhook".
  /(?:\A|\.)data\.(?:object|previous_attributes)\z/,
  :body_blocks # Not a secret: a whole email on every autosave would fill the log.
]

# Whoever has a signed address can open it, so its signed part stays out of the
# log. Rails signs a value as "<data>--<hex digest>": Active Storage links,
# /e/ images, tracking and unsubscribe links. An S3 or R2 link has it in the
# query. The data of a tracked click can have a "/" in it.
module SignedAddresses
  SIGNED = %r{(?:\A[\w%+-][\w%+/-]*=*|(?<=/track/c/)[\w%=+/-]+?|(?<![\w%+-])[\w%+-]+=*)(?:-|%2D){2}\h{40,64}(?!\h)}i
  MASK = ActiveSupport::ParameterFilter::FILTERED

  # Rails filters the query of a logged address, but not its path.
  module RequestPath
    def filtered_path = super.gsub(SIGNED, MASK)
  end

  module RedirectLocation
    def filtered_location = super.gsub(SIGNED, MASK)
  end
end

Rails.application.config.filter_parameters += [
  /\AX-Amz-(Signature|Credential)\z/i,
  # Anthropic's keys, whatever the field is called.
  ->(_name, value) { value.replace(SignedAddresses::MASK) if value.is_a?(String) && value.include?("sk-ant-") },
  ->(_name, value) { value.replace(SignedAddresses::MASK) if value.is_a?(String) && value.match?(SignedAddresses::SIGNED) }
]

ActiveSupport.on_load(:action_dispatch_request) { prepend SignedAddresses::RequestPath }
ActiveSupport.on_load(:action_dispatch_response) { prepend SignedAddresses::RedirectLocation }
