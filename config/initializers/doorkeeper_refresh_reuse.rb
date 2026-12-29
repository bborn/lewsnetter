# frozen_string_literal: true

# A refresh token is retired when the access token it was exchanged for is
# first used. Seeing it again after that means someone else has a copy, and we
# can't tell which of the two is the real client. Doorkeeper only refuses the
# request, so this also ends the connection, as RFC 9700 section 4.14.2 asks.
module DoorkeeperRefreshReuse
  private

  def validate_token
    super.tap { refresh_token.end_connection! if refresh_token&.revoked? }
  end
end

Rails.application.config.to_prepare do
  Platform::AccessToken.include(Oauth::ConnectedToken)
  unless Doorkeeper::OAuth::RefreshTokenRequest < DoorkeeperRefreshReuse
    Doorkeeper::OAuth::RefreshTokenRequest.prepend(DoorkeeperRefreshReuse)
  end
end
