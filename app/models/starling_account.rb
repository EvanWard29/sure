# frozen_string_literal: true

class StarlingAccount < ProviderAccount
  include CurrencyNormalizable, Encryptable
  include StarlingAccount::DataHelpers

  # Encrypt raw provider payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :starling_item

  # ProviderAccount links the account through account_providers.
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true

  # Scopes
  scope :with_linked, -> { joins(:account_provider) }
  scope :without_linked, -> { left_joins(:account_provider).where(account_providers: { id: nil }) }
  scope :ordered, -> { order(created_at: :desc) }

  # Callbacks
  after_destroy :enqueue_connection_cleanup

  # How the account flow reads an account payload (see StarlingItem::AccountCatalog).
  def self.name_for(account_data)
    account_data.with_indifferent_access[:name]
  end

  def self.currency_for(account_data)
    account_data.with_indifferent_access[:currency].presence || "GBP"
  end

  # StarlingItem::AccountFlow turns a savings goal into a savings account.
  def self.default_accountable_attributes(accountable_type)
    accountable_type == "Depository" ? { subtype: "checking" } : {}
  end

  # Idempotently create or update AccountProvider link
  # CRITICAL: After creation, reload association to avoid stale nil
  def ensure_account_provider!(linked_account)
    return nil unless linked_account

    provider = account_provider || build_account_provider
    provider.account = linked_account
    provider.save!

    # Reload to clear cached nil value
    reload_account_provider
    account_provider
  end

  def upsert_from_starling!(account_data)
    data = sdk_object_to_hash(account_data).with_indifferent_access

    update!(
      account_id: data[:id].to_s,
      name: data[:name],
      current_balance: parse_decimal(data[:balance]),
      currency: data[:currency],
      account_type: data[:account_type],
      category_uid: data[:category_uid],
      parent_account_uid: data[:parent_account_uid],
      opened_at: data[:opened_at].presence && Time.zone.parse(data[:opened_at].to_s),
      provider: "Starling",
      institution_metadata: { name: "Starling Bank", domain: "starlingbank.com" },
      raw_payload: data[:raw]
    )
  end

  # Whether this is a Space of a current account, either a spending Space or a savings goal.
  def space?
    parent_account_uid.present?
  end

  def savings_goal?
    account_type == StarlingItem::AccountCatalog::SAVINGS_GOAL_ACCOUNT_TYPE
  end

  # Whether syncs read the feed back to the day Starling opened the account: it said when
  # that was, and no start date chosen by the user cuts the history short. A Space's
  # opened_at is its current account's, the earliest it can have been opened.
  def full_history?
    return false unless opened_at

    [ sync_start_date, starling_item.sync_start_date ].compact.all? { |date| date.in_time_zone <= opened_at }
  end

  # The Spaces of this current account.
  def spaces
    starling_item.starling_accounts.where(parent_account_uid: account_id)
  end

  # The balance Sure should show: for a current account, Starling's total less every
  # Space linked to its own Sure account (those carry their own balance). A Space that
  # is not linked stays inside the current account's balance.
  def reported_balance
    balance = current_balance || 0
    return balance if space?

    balance - (spaces.with_linked.sum(:current_balance) || 0)
  end

  def balance_for(_accountable_type)
    reported_balance
  end

  def upsert_starling_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  private

    def enqueue_connection_cleanup
      return unless starling_item

      StarlingConnectionCleanupJob.perform_later(
        starling_item_id: starling_item.id,
        account_id: id
      )
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Starling account #{id}, defaulting to GBP")
    end
end
