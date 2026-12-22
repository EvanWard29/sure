# frozen_string_literal: true

# Lists, links and sets up Starling accounts. ProviderItem::AccountFlow does
# the work; the hooks below supply what only Starling knows.
class StarlingItem::AccountFlow < ProviderItem::AccountFlow
  # The StarlingItem params whose change makes the cached account list stale:
  # the connection fields declared to the generator.
  def self.cache_sensitive_params
    %i[api_key]
  end

  private

    # The current accounts and Spaces the token can see (see StarlingItem::AccountCatalog).
    def fetch_accounts
      provider = item&.starling_provider
      raise NoApiTokenError unless provider.present?

      StarlingItem::AccountCatalog.new(provider).accounts
    end

    def resolve_item(item_id)
      StarlingItem.resolve_for(family: family, starling_item_id: item_id)
    end

    def provider_error_class
      Provider::Starling::Error
    end

    def upsert_provider_account!(account_id, account_data)
      starling_account = item.starling_accounts.find_or_initialize_by(account_id: account_id.to_s)
      starling_account.upsert_from_starling!(account_data)
      starling_account
    end

    def provider_account_snapshot_changed?(starling_account, account_data)
      data = account_data.with_indifferent_access

      expected = {
        name: data[:name],
        currency: data[:currency],
        current_balance: starling_account.send(:parse_decimal, data[:balance]),
        account_type: data[:account_type],
        category_uid: data[:category_uid],
        parent_account_uid: data[:parent_account_uid]
      }

      expected.any? { |attribute, value| starling_account.public_send(attribute) != value }
    end
end
