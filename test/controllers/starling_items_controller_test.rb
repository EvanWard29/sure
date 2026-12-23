# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingItemsControllerTest < ActionDispatch::IntegrationTest
  include StarlingTestHelper

  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
    @item = create_starling_item(@family)
    Provider::Starling.any_instance.stubs(:sleep)
    stub_starling_json("/accounts", { accounts: [
      { accountUid: ACCOUNT_UID, accountType: "PRIMARY", defaultCategory: CATEGORY_UID, currency: "GBP", createdAt: "2020-01-01T00:00:00.000Z", name: "Personal" }
    ] })
    stub_starling_json("/accounts/#{ACCOUNT_UID}/balance", { totalEffectiveBalance: money(100_000) })
    stub_starling_json("/account/#{ACCOUNT_UID}/spaces", { spendingSpaces: [
      { spaceUid: SPACE_UID, name: "Holiday", balance: money(30_000), spendingSpaceType: "EXPENSE", state: "ACTIVE" }
    ], savingsGoals: [
      { savingsGoalUid: "goal", name: "Rainy day", totalSaved: money(5_000), state: "ACTIVE" }
    ] })
  end

  test "creates a connection" do
    assert_difference -> { @family.starling_items.count }, 1 do
      post starling_items_url, params: { starling_item: { name: "Joint", api_key: "another-token" } }
    end
  end

  test "a blank token on update keeps the stored one" do
    patch starling_item_url(@item), params: { starling_item: { name: "Renamed", api_key: "" } }

    assert_equal [ "Renamed", "test-token" ], @item.reload.values_at(:name, :api_key)
  end

  test "cannot update another family's connection" do
    other = create_starling_item(families(:empty))

    patch starling_item_url(other), params: { starling_item: { name: "Taken" } }

    assert_response :not_found
    assert_equal "Starling", other.reload.name
  end

  test "lists current accounts and Spaces to link" do
    get select_accounts_starling_items_url(starling_item_id: @item.id, accountable_type: "Depository")

    assert_response :success
    assert_includes response.body, "Personal - Holiday"
    assert_includes response.body, "Current account"
    assert_includes response.body, "Personal - Rainy day"
    assert_includes response.body, "Savings Space"
  end

  test "links a chosen account" do
    assert_difference -> { @family.accounts.count }, 1 do
      post link_accounts_starling_items_url, params: { starling_item_id: @item.id, account_ids: [ ACCOUNT_UID ], accountable_type: "Depository" }
    end

    linked = @item.starling_accounts.find_by!(account_id: ACCOUNT_UID).current_account
    assert_equal [ "GBP", "Depository", "checking" ], [ linked.currency, linked.accountable_type, linked.subtype ]
  end

  test "a savings goal links as a savings account" do
    post link_accounts_starling_items_url, params: { starling_item_id: @item.id, account_ids: [ "goal" ], accountable_type: "Depository" }

    assert_equal "savings", @item.starling_accounts.find_by!(account_id: "goal").current_account.subtype
  end

  test "a type chosen at setup is kept for a savings goal" do
    goal = create_starling_account(@item, id: "goal", name: "Rainy day", parent: ACCOUNT_UID, account_type: "SAVINGS_GOAL")

    post complete_account_setup_starling_item_url(@item), params: {
      account_types: { goal.id => "Depository" }, account_subtypes: { goal.id => "checking" }
    }

    assert_equal "checking", goal.reload.current_account.subtype
  end

  test "setup starts current accounts as depository and Spaces as skipped" do
    main = create_starling_account(@item)
    space = create_starling_account(@item, id: SPACE_UID, name: "Personal - Holiday", balance: "300.00", parent: ACCOUNT_UID)

    get setup_accounts_starling_item_url(@item)

    assert_response :success
    assert_select "input[name=?][value=?]", "account_types[#{main.id}]", "Depository"
    assert_select "input[name=?][value=?]", "account_types[#{space.id}]", "skip"
  end

  test "the provider settings warn until the family sets a time zone" do
    warning = I18n.t("starling_items.provider_panel.timezone_warning.title")

    @item.family.update!(timezone: nil)
    get connect_form_settings_providers_url(provider_key: "starling")
    assert_response :success
    assert_includes response.body, warning
    assert_includes response.body, settings_preferences_path

    @item.family.update!(timezone: "Europe/London")
    get connect_form_settings_providers_url(provider_key: "starling")
    assert_response :success
    assert_not_includes response.body, warning
  end

  test "renders on the accounts and provider settings pages" do
    create_starling_account(@item, linked: true)

    get accounts_url
    assert_response :success
    assert_includes response.body, @item.name

    get settings_providers_url
    assert_response :success
    assert_includes response.body, "Starling"
  end
end
