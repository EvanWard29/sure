# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingAccount::Transactions::ProcessorTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    @family = families(:dylan_family)
    @family.update!(timezone: "Europe/London")
    @item = create_starling_item(@family)
    @main = create_starling_account(@item, linked: true)
  end

  test "imports an outgoing payment as a positive entry named for the counterparty" do
    item = feed_item(amount: money(1234), direction: "OUT")

    process(@main, item)

    entry = entry_for(@main, item)
    assert_equal BigDecimal("12.34"), entry.amount
    assert_equal "GBP", entry.currency
    assert_equal "Corner Shop", entry.name
    assert_equal "starling", entry.source
  end

  test "imports incoming money as a negative entry" do
    item = feed_item(amount: money(250_000), direction: "IN", counterPartyName: "Employer")

    process(@main, item)

    assert_equal BigDecimal("-2500"), entry_for(@main, item).amount
  end

  test "dates an entry in the family timezone from when it was made" do
    item = feed_item(transactionTime: "2026-06-01T23:30:00.000Z", settlementTime: "2026-06-04T10:00:00.000Z")

    process(@main, item)

    assert_equal Date.new(2026, 6, 2), entry_for(@main, item).date
  end

  test "falls back to the settlement time when there is no transaction time" do
    item = feed_item(transactionTime: nil, settlementTime: "2026-06-04T10:00:00.000Z")

    process(@main, item)

    assert_equal Date.new(2026, 6, 4), entry_for(@main, item).date
  end

  test "a pending payment keeps its date when it settles" do
    item = feed_item(status: "PENDING", transactionTime: "2026-06-01T10:00:00.000Z", settlementTime: nil)
    process(@main, item)
    process(@main, item.merge(status: "SETTLED", settlementTime: "2026-06-04T10:00:00.000Z"))

    assert_equal Date.new(2026, 6, 1), entry_for(@main, item).date
    assert_not entry_for(@main, item).entryable.pending?
  end

  test "moves an entry imported under its settlement date, unless a person edited it" do
    item = feed_item(transactionTime: "2026-06-01T10:00:00.000Z", settlementTime: "2026-06-04T10:00:00.000Z")
    process(@main, item)
    entry = entry_for(@main, item)

    entry.update!(date: Date.new(2026, 6, 4))
    process(@main, item)
    assert_equal Date.new(2026, 6, 1), entry.reload.date

    entry.update!(date: Date.new(2026, 6, 4), user_modified: true)
    process(@main, item)
    assert_equal Date.new(2026, 6, 4), entry.reload.date
  end

  test "keeps minor units right for zero decimal currencies" do
    jpy = create_starling_account(@item, id: "jpy-account", currency: "JPY", linked: true)
    item = feed_item(amount: money(1500, "JPY"))

    process(jpy, item)

    assert_equal BigDecimal("1500"), entry_for(jpy, item).amount
  end

  test "stores reference, category and status under the starling namespace" do
    item = feed_item

    process(@main, item)

    extra = entry_for(@main, item).entryable.extra["starling"]
    assert_equal "Groceries", extra["reference"]
    assert_equal "GROCERIES", extra["spending_category"]
    assert_equal "SETTLED", extra["status"]
    assert_equal false, extra["pending"]
    assert_equal item[:feedItemUid], extra["feed_item_uid"]
  end

  test "does not categorise automatically" do
    item = feed_item

    process(@main, item)

    assert_nil entry_for(@main, item).entryable.category
  end

  test "imports pending items flagged as pending" do
    item = feed_item(status: "PENDING", settlementTime: nil)

    process(@main, item)

    transaction = entry_for(@main, item).entryable
    assert transaction.extra.dig("starling", "pending")
    assert transaction.pending?
  end

  test "skips pending items when pending is switched off" do
    previous = Rails.configuration.x.starling.include_pending
    Rails.configuration.x.starling.include_pending = false
    item = feed_item(status: "PENDING")

    result = process(@main, item)

    assert_nil entry_for(@main, item)
    assert_equal 1, result[:skipped]
  ensure
    Rails.configuration.x.starling.include_pending = previous
  end

  test "a pending item that settles under the same uid becomes settled" do
    uid = SecureRandom.uuid
    process(@main, feed_item(feedItemUid: uid, status: "PENDING", settlementTime: nil))
    process(@main, feed_item(feedItemUid: uid, status: "SETTLED"))

    entries = @main.current_account.entries.where(external_id: uid)
    assert_equal 1, entries.count
    assert_not entries.first.entryable.pending?
  end

  test "skips statuses other than settled and pending" do
    %w[UPCOMING UPCOMING_CANCELLED DECLINED RETRYING ACCOUNT_CHECK REVERSED REFUNDED].each do |status|
      item = feed_item(status: status)

      result = process(@main, item)

      assert_nil entry_for(@main, item), "#{status} should not be imported"
      assert_equal 1, result[:skipped]
    end
  end

  test "removes an untouched pending entry once Starling declines it" do
    uid = SecureRandom.uuid
    process(@main, feed_item(feedItemUid: uid, status: "PENDING", settlementTime: nil))
    assert @main.current_account.entries.exists?(external_id: uid)

    process(@main, feed_item(feedItemUid: uid, status: "DECLINED"))

    assert_not @main.current_account.entries.exists?(external_id: uid)
  end

  test "keeps a settled entry even if the same uid later shows as reversed" do
    uid = SecureRandom.uuid
    process(@main, feed_item(feedItemUid: uid, status: "SETTLED"))

    process(@main, feed_item(feedItemUid: uid, status: "REVERSED"))

    assert @main.current_account.entries.exists?(external_id: uid)
  end

  test "records the original currency and amount of a foreign payment" do
    item = feed_item(amount: money(1000), sourceAmount: money(1200, "EUR"), exchangeRate: 1.2)

    process(@main, item)

    extra = entry_for(@main, item).entryable.extra["starling"]
    assert_equal "EUR", extra["fx_from"]
    assert_equal "12.0", extra["fx_amount"]
    assert_equal 1.2, extra["exchange_rate"]
    assert_equal "GBP", entry_for(@main, item).currency
  end

  test "records no foreign amount when the source currency matches the account" do
    item = feed_item(sourceAmount: money(1234))

    process(@main, item)

    assert_nil entry_for(@main, item).entryable.extra["starling"]["fx_from"]
  end

  test "is idempotent" do
    item = feed_item

    2.times { process(@main, item) }

    assert_equal 1, @main.current_account.entries.where(external_id: item[:feedItemUid]).count
  end

  test "reports an item it cannot read as failed without stopping the rest" do
    good = feed_item
    bad = feed_item(amount: nil)

    result = process(@main, bad, good)

    assert_equal 1, result[:failed]
    assert_not result[:success]
    assert entry_for(@main, good)
  end

  # --- transfers -----------------------------------------------------------

  test "skips an internal transfer to a Space that is not linked" do
    create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID)
    item = feed_item(source: "INTERNAL_TRANSFER", counterPartyUid: SPACE_UID, counterPartyName: "Holiday")

    result = process(@main, item)

    assert_nil entry_for(@main, item)
    assert_equal 1, result[:skipped]
  end

  test "imports an internal transfer to a linked Space as a funds movement" do
    create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID, linked: true)
    item = feed_item(source: "INTERNAL_TRANSFER", counterPartyUid: SPACE_UID, counterPartyName: "Holiday")

    process(@main, item)

    assert_equal "funds_movement", entry_for(@main, item).entryable.kind
  end

  test "skips an internal transfer with an unrelated counterparty" do
    create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID, linked: true)
    item = feed_item(source: "INTERNAL_TRANSFER", counterPartyUid: SecureRandom.uuid)

    process(@main, item)

    assert_nil entry_for(@main, item)
  end

  test "a Space feed always imports its internal transfers" do
    space = create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID, linked: true)
    item = feed_item(source: "INTERNAL_TRANSFER", direction: "IN", categoryUid: SPACE_UID, counterPartyUid: ACCOUNT_UID)

    process(space, item)

    assert_equal "funds_movement", entry_for(space, item).entryable.kind
  end

  test "the two legs of a transfer between an account and its linked Space are paired" do
    space = create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID, linked: true)
    out_leg = feed_item(source: "INTERNAL_TRANSFER", direction: "OUT", amount: money(5000), counterPartyUid: SPACE_UID, counterPartyName: "Holiday")
    in_leg = feed_item(source: "INTERNAL_TRANSFER", direction: "IN", amount: money(5000), categoryUid: SPACE_UID, counterPartyUid: ACCOUNT_UID, counterPartyName: "Personal")

    process(@main, out_leg)
    process(space, in_leg)

    assert_difference -> { Transfer.count }, 1 do
      @family.auto_match_transfers!
    end
  end

  test "a round-up into a linked Space gets its outgoing leg and pairs with the Space's" do
    space = create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID, linked: true)
    payment = feed_item(amount: money(1234), roundUp: { goalCategoryUid: SPACE_UID, amount: money(66) })
    arrival = feed_item(source: "INTERNAL_TRANSFER", direction: "IN", amount: money(66), settlementTime: payment[:transactionTime], categoryUid: SPACE_UID, counterPartyUid: CATEGORY_UID)

    2.times { process(@main, payment) }
    process(space, arrival)

    legs = @main.current_account.entries.where(external_id: "#{payment[:feedItemUid]}:round_up")
    assert_equal [ [ BigDecimal("0.66"), Date.new(2026, 6, 1) ] ], legs.pluck(:amount, :date)
    assert_equal "funds_movement", legs.first.entryable.kind
    assert_equal BigDecimal("12.34"), entry_for(@main, payment).amount
    assert_difference(-> { Transfer.count }, 1) { @family.auto_match_transfers! }
  end

  test "a round-up into a Space that is not linked stays in the account balance" do
    create_starling_account(@item, id: SPACE_UID, parent: ACCOUNT_UID)

    process(@main, feed_item(roundUp: { goalCategoryUid: SPACE_UID, amount: money(66) }))

    assert_equal 1, @main.current_account.entries.where(source: "starling").count
  end

  private

    def process(starling_account, *items)
      starling_account.update!(raw_transactions_payload: items.map { |item| item.deep_stringify_keys })
      StarlingAccount::Transactions::Processor.new(starling_account.reload).process
    end

    def entry_for(starling_account, item)
      starling_account.current_account.entries.find_by(external_id: item[:feedItemUid])
    end
end
