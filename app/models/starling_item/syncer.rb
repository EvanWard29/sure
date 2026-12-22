# frozen_string_literal: true

class StarlingItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Starling::AuthenticationError)
    end

    def user_safe_error_message(error)
      return I18n.t("starling_items.syncer.rate_limited") if error.is_a?(Provider::Starling::RateLimitError)

      super
    end
end
