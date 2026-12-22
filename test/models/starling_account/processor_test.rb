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
end
