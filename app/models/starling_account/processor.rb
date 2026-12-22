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
end
