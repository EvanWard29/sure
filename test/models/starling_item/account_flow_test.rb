# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingItem::AccountFlowTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    Rails.cache.clear
    @family = families(:dylan_family)
    @item = create_starling_item(@family)
    Provider::Starling.any_instance.stubs(:sleep)
    stub_starling_json("/accounts", { accounts: [
      { accountUid: ACCOUNT_UID, accountType: "PRIMARY", defaultCategory: CATEGORY_UID, currency: "GBP", createdAt: "2020-01-01T00:00:00.000Z", name: "Personal" }
    ] })
    stub_starling_json("/accounts/#{ACCOUNT_UID}/balance", { totalEffectiveBalance: money(100_000) })
    stub_starling_json("/account/#{ACCOUNT_UID}/spaces", { spendingSpaces: [
      { spaceUid: SPACE_UID, name: "Holiday", balance: money(30_000), spendingSpaceType: "EXPENSE", state: "ACTIVE" }
    ] })
  end

  test "offers current accounts and Spaces for linking" do
    result = StarlingItem::AccountFlow.new(family: @family, item: @item).select_accounts_result(accountable_type: "Depository")

    assert result.success?
    assert_equal [ ACCOUNT_UID, SPACE_UID ], result.available_accounts.map { |account| account.with_indifferent_access[:id] }
  end

  test "reports a connection without credentials as needing setup" do
    assert_nil StarlingItem.resolve_for(family: @family, starling_item_id: SecureRandom.uuid)
    assert_equal @item, StarlingItem.resolve_for(family: @family)
  end

  test "stores a listed account as a StarlingAccount" do
    flow = StarlingItem::AccountFlow.new(family: @family, item: @item)

    flow.send(:upsert_provider_account!, SPACE_UID, { id: SPACE_UID, name: "Personal - Holiday", currency: "GBP", account_type: "SPACE", category_uid: SPACE_UID, parent_account_uid: ACCOUNT_UID, balance: "300.0" })

    stored = @item.starling_accounts.find_by!(account_id: SPACE_UID)
    assert stored.space?
    assert_equal BigDecimal("300"), stored.current_balance
    assert_not flow.send(:provider_account_snapshot_changed?, stored, { id: SPACE_UID, name: "Personal - Holiday", currency: "GBP", account_type: "SPACE", category_uid: SPACE_UID, parent_account_uid: ACCOUNT_UID, balance: "300.0" })
    assert flow.send(:provider_account_snapshot_changed?, stored, { id: SPACE_UID, name: "Personal - Holiday", currency: "GBP", account_type: "SPACE", category_uid: SPACE_UID, parent_account_uid: ACCOUNT_UID, balance: "250.0" })
  end

  test "setting up an account with its Space takes the Space out of the balance from the start" do
    main = create_starling_account(@item, balance: "1000.00")
    space = create_starling_account(@item, id: SPACE_UID, balance: "300.00", parent: ACCOUNT_UID)

    result = complete_setup(main, space)

    assert_equal 2, result.created_count
    assert_equal BigDecimal("700"), current_account(main).balance
    assert_equal BigDecimal("700"), current_account(main).valuations.opening_anchor.first.entry.amount
    assert_equal BigDecimal("300"), current_account(space).balance
  end

  test "setting up a Space later takes it out of the linked account's balance straight away" do
    main = create_starling_account(@item, balance: "1000.00")
    space = create_starling_account(@item, id: SPACE_UID, balance: "300.00", parent: ACCOUNT_UID)

    complete_setup(main)
    assert_equal BigDecimal("1000"), current_account(main).balance

    complete_setup(space)
    assert_equal BigDecimal("700"), current_account(main).balance
    assert_equal BigDecimal("700"), current_account(main).cash_balance
  end

  test "a skipped Space stays in the account's balance" do
    main = create_starling_account(@item, balance: "1000.00")
    space = create_starling_account(@item, id: SPACE_UID, balance: "300.00", parent: ACCOUNT_UID)

    StarlingItem::AccountFlow.new(family: @family, item: @item)
      .complete_setup!(account_types: { main.id => "Depository", space.id => "skip" }, account_subtypes: {})

    assert_equal BigDecimal("1000"), current_account(main).balance
    assert_nil current_account(space)
  end

  private

    def complete_setup(*starling_accounts)
      StarlingItem::AccountFlow.new(family: @family, item: @item)
        .complete_setup!(account_types: starling_accounts.to_h { |account| [ account.id, "Depository" ] }, account_subtypes: {})
    end

    def current_account(starling_account)
      StarlingAccount.find(starling_account.id).current_account
    end
end
