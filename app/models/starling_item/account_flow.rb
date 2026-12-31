# frozen_string_literal: true

# Lists, links and sets up Starling accounts. ProviderItem::AccountFlow does
# the work; the hooks below supply what only Starling knows.
class StarlingItem::AccountFlow < ProviderItem::AccountFlow
  # The StarlingItem params whose change makes the cached account list stale:
  # the connection fields declared to the generator.
  def self.cache_sensitive_params
    %i[api_key]
  end

  # The kit's default subtype cannot depend on the account, so savings goals get theirs here.
  def link_new_accounts!(account_ids:, accountable_type:, account_extras: {})
    result = super
    return result unless accountable_type == "Depository"

    goals = item.starling_accounts.where(account_type: StarlingItem::AccountCatalog::SAVINGS_GOAL_ACCOUNT_TYPE)
    goal_account_ids = goals.filter_map { |goal| goal.current_account&.id }

    result.created_accounts.each do |account|
      account.accountable.update!(subtype: "savings") if goal_account_ids.include?(account.id)
    end

    result
  end

  # A current account's balance leaves out its linked Spaces, so Spaces are linked first,
  # and an account linked earlier is updated now instead of at the next sync.
  def complete_setup!(account_types:, account_subtypes:, account_extras: {})
    space_ids = item.starling_accounts.where.not(parent_account_uid: nil).ids
    spaces, current_accounts = account_types.to_h.partition { |id, _type| space_ids.include?(id.to_s) }

    result = super(account_types: (spaces + current_accounts).to_h, account_subtypes: account_subtypes, account_extras: account_extras)
    take_linked_spaces_out_of_balances if result.created_accounts.any?
    result
  end

  private

    def take_linked_spaces_out_of_balances
      item.linked_starling_accounts.includes(account_provider: :account).each do |starling_account|
        next if starling_account.space? || starling_account.spaces.with_linked.none?

        balance = starling_account.reported_balance
        starling_account.current_account.update!(balance: balance, cash_balance: balance)
      end
    end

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
