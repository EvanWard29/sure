# frozen_string_literal: true

module StarlingItem::Provided
  extend ActiveSupport::Concern

  def starling_provider
    return nil unless credentials_configured?

    Provider::Starling.new(
      api_key: api_key
    )
  end

  # Returns credentials hash for API calls that need them passed explicitly
  def starling_credentials
    return nil unless credentials_configured?

    {
      api_key: api_key
    }
  end
end
