# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingItem::ImporterTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    travel_to Time.utc(2026, 5, 1, 12)
    @family = families(:dylan_family)
    @item = create_starling_item(@family)
    @provider = Provider::Starling.new(api_key: "test-token")
    @provider.stubs(:sleep)
    @feed_path = "#{API}/feed/account/#{ACCOUNT_UID}/category/#{CATEGORY_UID}/paginated-transactions"
    stub_catalog
  end

  test "stores accounts and Spaces but reads feeds only for linked ones" do
    feed = stub_request(:get, /paginated-transactions/).to_return(status: 200, body: { feedItems: [] }.to_json)

    result = import

    assert result[:success]
    assert_equal [ ACCOUNT_UID, SPACE_UID ].sort, @item.starling_accounts.pluck(:account_id).sort
    assert_equal "SPACE", @item.starling_accounts.find_by(account_id: SPACE_UID).account_type
    assert_not_requested feed
  end

  test "backfills a linked account from its creation date in windows and stores the feed" do
    account = linked_account
    stub_request(:get, @feed_path).with(query: hash_including("minTransactionTimestamp")).to_return(
      { status: 200, body: { feedItems: [ feed_item(feedItemUid: "one") ] }.to_json },
      { status: 200, body: { feedItems: [ feed_item(feedItemUid: "two") ] }.to_json }
    )

    import

    account.reload
    assert_equal %w[one two], account.raw_transactions_payload.map { |item| item["feedItemUid"] }
    assert_in_delta Time.current.to_f, account.synced_through.to_f, 1
    assert_requested :get, @feed_path, query: hash_including({}), times: 2
  end

  test "resumes a week behind where the last sync finished" do
    account = linked_account
    account.update!(synced_through: 2.days.ago)
    stub_request(:get, @feed_path).with(query: hash_including("minTransactionTimestamp")).to_return(status: 200, body: { feedItems: [] }.to_json)

    import

    assert_requested(:get, @feed_path, query: hash_including({}), times: 1) do |request|
      since = Time.parse(request.uri.query_values["minTransactionTimestamp"])
      (since.to_f - 9.days.ago.to_f).abs < 1
    end
  end

  test "sync_start_date shortens the backfill" do
    linked_account
    @item.update!(sync_start_date: 10.days.ago)
    stub_empty_feed

    import

    assert_feed_requested_since 10.days.ago
  end

  test "a sync window later than an interrupted backfill leaves no gap" do
    linked_account.update!(synced_through: 60.days.ago)
    stub_empty_feed

    import(sync_start_date: 5.days.ago.to_date)

    assert_feed_requested_since 67.days.ago
  end

  test "a sync window can read further back than the last sync" do
    linked_account.update!(synced_through: 1.day.ago)
    stub_empty_feed

    import(sync_start_date: Date.new(2026, 4, 1))

    assert_feed_requested_since Date.new(2026, 4, 1).in_time_zone
  end

  test "reaches back to an item that is still pending so its settlement is seen" do
    pending = feed_item(status: "PENDING", settlementTime: nil, transactionTime: 20.days.ago.iso8601)
    linked_account.update!(synced_through: 1.day.ago, raw_transactions_payload: [ pending.deep_stringify_keys ])
    stub_empty_feed

    import

    assert_feed_requested_since 20.days.ago
  end

  test "replaces a stored item with its newer version" do
    account = linked_account
    account.update!(raw_transactions_payload: [ feed_item(feedItemUid: "x", status: "PENDING").deep_stringify_keys ], synced_through: 1.day.ago)
    stub_request(:get, @feed_path).with(query: hash_including("minTransactionTimestamp"))
      .to_return(status: 200, body: { feedItems: [ feed_item(feedItemUid: "x", status: "SETTLED") ] }.to_json)

    import

    assert_equal [ "SETTLED" ], account.reload.raw_transactions_payload.map { |item| item["status"] }
  end

  test "a long rate limit keeps earlier windows and fails the sync" do
    account = linked_account
    stub_request(:get, @feed_path).with(query: hash_including("minTransactionTimestamp")).to_return(
      { status: 200, body: { feedItems: [ feed_item(feedItemUid: "kept") ] }.to_json },
      { status: 429, headers: { "Retry-After" => "86400" } }
    )

    assert_raises(Provider::Starling::RateLimitError) { import }

    account.reload
    assert_equal [ "kept" ], account.raw_transactions_payload.map { |item| item["feedItemUid"] }
    assert_in_delta (Time.utc(2026, 1, 1) + StarlingItem::Importer::WINDOW).to_f, account.synced_through.to_f, 1
  end

  test "an authentication failure marks the connection as needing an update" do
    WebMock.reset!
    stub_request(:get, "#{API}/accounts").to_return(status: 401)

    assert_raises(Provider::Starling::AuthenticationError) { import }

    assert @item.reload.requires_update?
  end

  test "a failed feed request is counted without failing other accounts" do
    linked_account
    stub_request(:get, @feed_path).with(query: hash_including("minTransactionTimestamp")).to_return(status: 500)

    result = import

    assert_not result[:success]
    assert_equal 1, result[:transactions_failed]
  end

  test "prunes unlinked accounts Starling no longer reports but keeps linked ones" do
    gone = create_starling_account(@item, id: "gone-unlinked", name: "Gone")
    kept = create_starling_account(@item, id: "gone-linked", name: "Kept", linked: true)
    stub_request(:get, /paginated-transactions/).to_return(status: 200, body: { feedItems: [] }.to_json)

    import

    assert_not StarlingAccount.exists?(gone.id)
    assert StarlingAccount.exists?(kept.id)
  end

  private

    def stub_empty_feed
      stub_request(:get, @feed_path).with(query: hash_including("minTransactionTimestamp")).to_return(status: 200, body: { feedItems: [] }.to_json)
    end

    def assert_feed_requested_since(time)
      assert_requested(:get, @feed_path, query: hash_including({}), times: 1) do |request|
        (Time.parse(request.uri.query_values["minTransactionTimestamp"]) - time).abs < 1
      end
    end

    def import(**options)
      StarlingItem::Importer.new(@item.reload, starling_provider: @provider, **options).import
    end

    def linked_account
      create_starling_account(@item, linked: true, opened_at: Time.utc(2026, 1, 1))
    end

    def stub_catalog
      stub_starling_json("/accounts", { accounts: [
        { accountUid: ACCOUNT_UID, accountType: "PRIMARY", defaultCategory: CATEGORY_UID, currency: "GBP", createdAt: "2026-01-01T00:00:00.000Z", name: "Personal" }
      ] })
      stub_starling_json("/accounts/#{ACCOUNT_UID}/balance", { effectiveBalance: money(70_000), totalEffectiveBalance: money(100_000) })
      stub_starling_json("/account/#{ACCOUNT_UID}/spaces", { spendingSpaces: [
        { spaceUid: SPACE_UID, name: "Holiday", balance: money(30_000), spendingSpaceType: "EXPENSE", state: "ACTIVE" }
      ] })
    end
end
