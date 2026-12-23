# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingAccount::ProcessorTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    @family = families(:dylan_family)
    @item = create_starling_item(@family)
  end

  test "does nothing without a linked account" do
    starling_account = create_starling_account(@item)

    assert_nil StarlingAccount::Processor.new(starling_account).process
  end

  test "sets the Sure balance from the Starling balance" do
    starling_account = create_starling_account(@item, balance: "1234.56", linked: true)

    StarlingAccount::Processor.new(starling_account).process

    account = starling_account.current_account.reload
    assert_equal BigDecimal("1234.56"), account.balance
    assert_equal "GBP", account.currency
  end

  test "an unlinked Space stays inside the account balance" do
    main = create_starling_account(@item, balance: "1000.00", linked: true)
    create_starling_account(@item, id: SPACE_UID, balance: "300.00", parent: ACCOUNT_UID)

    StarlingAccount::Processor.new(main).process

    assert_equal BigDecimal("1000"), main.current_account.reload.balance
  end

  test "a linked Space is taken out of the account balance and carries its own" do
    main = create_starling_account(@item, balance: "1000.00", linked: true)
    space = create_starling_account(@item, id: SPACE_UID, balance: "300.00", parent: ACCOUNT_UID, linked: true)

    StarlingAccount::Processor.new(main).process
    StarlingAccount::Processor.new(space).process

    assert_equal BigDecimal("700"), main.current_account.reload.balance
    assert_equal BigDecimal("300"), space.current_account.reload.balance
  end

  test "a linked savings goal is taken out of the account balance" do
    main = create_starling_account(@item, balance: "1000.00", linked: true)
    create_starling_account(@item, id: "goal", balance: "50.00", parent: ACCOUNT_UID, account_type: "SAVINGS_GOAL", linked: true)

    StarlingAccount::Processor.new(main).process

    assert_equal BigDecimal("950"), main.current_account.reload.balance
  end

  test "processes the stored feed into entries" do
    starling_account = create_starling_account(
      @item, linked: true,
      raw_transactions_payload: [ feed_item(feedItemUid: "t1").deep_stringify_keys ]
    )

    result = StarlingAccount::Processor.new(starling_account).process

    assert result[:transactions_processed]
    assert_equal 1, starling_account.current_account.entries.where(source: "starling").count
  end

  test "a fully imported account opens at 0 the day before Starling opened it" do
    starling_account = create_anchored_starling_account

    StarlingAccount::Processor.new(starling_account).process

    account = starling_account.current_account
    assert_equal [ BigDecimal("0"), Date.new(2023, 8, 30) ], opening_anchor(account)

    balances = Balance::ReverseCalculator.new(Account.find(account.id)).calculate.sort_by(&:date)
    assert_equal BigDecimal("0"), balances.first.balance
    assert_equal BigDecimal("100"), balances.find { |balance| balance.date == Date.new(2023, 9, 1) }.balance
    assert_equal BigDecimal("100"), balances.last.balance
  end

  test "a Space opens at 0 the day before its first transaction" do
    space = create_anchored_starling_account(id: SPACE_UID, parent: ACCOUNT_UID)

    StarlingAccount::Processor.new(space).process

    assert_equal [ BigDecimal("0"), Date.new(2023, 8, 31) ], opening_anchor(space.current_account)
  end

  test "a Space with no transactions gets its opening date once it has one" do
    space = create_anchored_starling_account(id: SPACE_UID, parent: ACCOUNT_UID)
    feed = space.raw_transactions_payload
    space.update!(raw_transactions_payload: [])
    before = opening_anchor(space.current_account)

    StarlingAccount::Processor.new(space).process
    assert_equal before, opening_anchor(space.current_account)

    space.update!(raw_transactions_payload: feed)
    StarlingAccount::Processor.new(StarlingAccount.find(space.id)).process
    assert_equal [ BigDecimal("0"), Date.new(2023, 8, 31) ], opening_anchor(space.current_account)
  end

  test "keeps an opening balance a person changed" do
    starling_account = create_anchored_starling_account
    entry = starling_account.current_account.valuations.opening_anchor.first.entry
    entry.update!(amount: 55, updated_at: 1.minute.from_now)

    StarlingAccount::Processor.new(starling_account).process

    assert_equal BigDecimal("55"), opening_anchor(starling_account.current_account).first
  end

  test "keeps the opening balance when the account has transactions from elsewhere" do
    starling_account = create_anchored_starling_account
    starling_account.current_account.entries.create!(
      name: "Manual", date: Date.new(2023, 9, 5), amount: 5, currency: "GBP", entryable: Transaction.new
    )

    StarlingAccount::Processor.new(starling_account).process

    assert_equal BigDecimal("100"), opening_anchor(starling_account.current_account).first
  end

  test "keeps the opening balance when a start date cuts the history short" do
    starling_account = create_anchored_starling_account
    starling_account.update!(sync_start_date: Date.new(2024, 1, 1))

    StarlingAccount::Processor.new(starling_account).process

    assert_equal BigDecimal("100"), opening_anchor(starling_account.current_account).first
  end

  private

    # Linked the way the account flow does it, so Sure sets its default opening anchor.
    def create_anchored_starling_account(**attrs)
      starling_account = create_starling_account(
        @item, balance: "100.00", opened_at: Time.utc(2023, 8, 31, 12),
        raw_transactions_payload: [
          feed_item(direction: "IN", amount: money(10_000), transactionTime: "2023-09-01T12:00:00.000Z", settlementTime: "2023-09-01T12:00:00.000Z").deep_stringify_keys
        ],
        **attrs
      )
      account = Account.create_and_sync(
        { family: @family, name: "Joint", balance: 100, currency: "GBP", accountable_type: "Depository" },
        skip_initial_sync: true
      )
      starling_account.ensure_account_provider!(account)
      starling_account
    end

    def opening_anchor(account)
      entry = Account.find(account.id).valuations.opening_anchor.first.entry
      [ entry.amount, entry.date ]
    end
end
