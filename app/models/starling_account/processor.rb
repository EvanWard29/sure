# frozen_string_literal: true

class StarlingAccount::Processor
  include StarlingAccount::DataHelpers

  attr_reader :starling_account

  def initialize(starling_account)
    @starling_account = starling_account
  end

  def process
    account = starling_account.current_account
    return unless account

    anchor_balance = update_account_balance(account)

    transactions_result = nil
    if starling_account.raw_transactions_payload.present?
      transactions_result = StarlingAccount::Transactions::Processor.new(starling_account).process
    end

    zero_opening_anchor(account)

    # Anchor the reported balance AFTER importing, never before. The anchor is judged
    # against the imported ledger, so the transactions for this sync must already be
    # persisted when it is written. See Account::CurrentBalanceManager.
    account.set_current_balance(anchor_balance) if anchor_balance

    account.broadcast_sync_complete

    { transactions_processed: transactions_result.present?, transactions: transactions_result }
  end

  private

    def update_account_balance(account)
      balance = starling_account.reported_balance

      account.assign_attributes(
        balance: balance,
        cash_balance: balance,
        currency: starling_account.currency || account.currency
      )
      account.save!

      # Returned to `process`, which anchors it once the import is done.
      balance
    end

    # An account whose whole history is imported opened at 0, but Sure creates it with
    # an opening anchor of today's balance two years back. That default is moved to 0 on
    # the day before Starling opened the account (or before its first entry, if earlier).
    # Starling does not say when a Space was opened, so a Space starts the day before its
    # first entry, and one with no transactions yet waits for them.
    # An opening balance a person entered, or an account with other transactions, is kept.
    def zero_opening_anchor(account)
      return unless starling_account.full_history?

      anchor = account.valuations.opening_anchor.includes(:entry).first&.entry
      return unless anchor && default_opening_anchor?(anchor)

      transactions = account.entries.where(entryable_type: "Transaction")
      return if transactions.where("entries.source IS DISTINCT FROM ?", "starling").exists?
      return if starling_account.space? && transactions.none?

      manager = Account::OpeningBalanceManager.new(account)
      opened_on = starling_account.opened_at.to_date unless starling_account.space?
      date = [ opened_on, manager.oldest_entry_date ].compact.min.prev_day
      result = manager.set_opening_balance(balance: 0, date: date)
      return unless result.error

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Could not set the opening balance to 0: #{result.error}",
        source: self.class.name,
        provider_key: "starling",
        family: account.family,
        metadata: { starling_account_id: starling_account.id }
      )
    end

    # Never changed since it was created with the account, two years back. It is dated in
    # the zone of the request that created it, hence the day either side.
    def default_opening_anchor?(entry)
      !entry.user_modified? &&
        (entry.updated_at - entry.created_at).abs < 1.second &&
        ((entry.created_at.utc - 2.years).to_date - entry.date).abs <= 1
    end
end
