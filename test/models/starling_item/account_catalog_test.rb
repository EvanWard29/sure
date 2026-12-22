# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingItem::AccountCatalogTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    @provider = Provider::Starling.new(api_key: "test-token")
    @provider.stubs(:sleep)
  end

  test "lists current accounts with their total balance and active Spaces" do
    stub_starling_json("/accounts", { accounts: [
      { accountUid: ACCOUNT_UID, accountType: "PRIMARY", defaultCategory: CATEGORY_UID, currency: "GBP", createdAt: "2020-01-01T00:00:00.000Z", name: "Personal" },
      { accountUid: "savings-1", accountType: "SAVINGS", defaultCategory: "c", currency: "GBP", createdAt: "2020-01-01T00:00:00.000Z", name: "Savings" }
    ] })
    stub_starling_json("/accounts/#{ACCOUNT_UID}/balance", { effectiveBalance: money(70_000), totalEffectiveBalance: money(100_000) })
    stub_starling_json("/account/#{ACCOUNT_UID}/spaces", {
      savingsGoals: [
        { savingsGoalUid: "goal", name: "Rainy day", totalSaved: money(5_000), state: "ACTIVE" },
        { savingsGoalUid: "old-goal", name: "Old", totalSaved: money(0), state: "ARCHIVED" }
      ],
      spendingSpaces: [
        { spaceUid: SPACE_UID, name: "Holiday", balance: money(30_000), spendingSpaceType: "EXPENSE", state: "ACTIVE" },
        { spaceUid: "archived", name: "Old", balance: money(0), spendingSpaceType: "EXPENSE", state: "ARCHIVED" }
      ]
    })

    accounts = StarlingItem::AccountCatalog.new(@provider).accounts

    assert_equal [ ACCOUNT_UID, SPACE_UID, "goal" ], accounts.map { |account| account[:id] }
    main, space, goal = accounts
    assert_equal [ "SAVINGS_GOAL", "Personal - Rainy day", "50.0", "goal", ACCOUNT_UID ],
      goal.values_at(:account_type, :name, :balance, :category_uid, :parent_account_uid)
    assert_equal "1000.0", main[:balance]
    assert_equal CATEGORY_UID, main[:category_uid]
    assert_nil main[:parent_account_uid]
    assert_equal "Personal - Holiday", space[:name]
    assert_equal "300.0", space[:balance]
    assert_equal SPACE_UID, space[:category_uid]
    assert_equal ACCOUNT_UID, space[:parent_account_uid]
  end

  test "keeps the accounts when a spaces listing fails and reports it incomplete" do
    stub_starling_json("/accounts", { accounts: [
      { accountUid: ACCOUNT_UID, accountType: "ADDITIONAL", defaultCategory: CATEGORY_UID, currency: "GBP", createdAt: "2020-01-01T00:00:00.000Z", name: "Joint" }
    ] })
    stub_starling_json("/accounts/#{ACCOUNT_UID}/balance", { effectiveBalance: money(500) })
    stub_request(:get, "#{API}/account/#{ACCOUNT_UID}/spaces").to_return(status: 500)

    catalog = StarlingItem::AccountCatalog.new(@provider)

    assert_equal [ ACCOUNT_UID ], catalog.accounts.map { |account| account[:id] }
    assert catalog.incomplete?
  end
end
