# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class Provider::StarlingTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    @provider = Provider::Starling.new(api_key: "test-token")
    @provider.stubs(:sleep)
    @feed_path = "/feed/account/#{ACCOUNT_UID}/category/#{CATEGORY_UID}/paginated-transactions"
  end

  test "requires an api key" do
    assert_raises(Provider::Starling::ConfigurationError) { Provider::Starling.new(api_key: " ") }
  end

  test "sends the token as a bearer header" do
    stub = stub_request(:get, "#{API}/accounts")
      .with(headers: { "Authorization" => "Bearer test-token" })
      .to_return(status: 200, body: { accounts: [] }.to_json)

    assert_equal [], @provider.list_accounts
    assert_requested stub
  end

  test "returns spending spaces and savings goals" do
    stub_starling_json("/account/#{ACCOUNT_UID}/spaces", { savingsGoals: [ { savingsGoalUid: "x" } ], spendingSpaces: [ { spaceUid: SPACE_UID } ] })

    spaces = @provider.get_spaces(account_uid: ACCOUNT_UID)
    assert_equal [ SPACE_UID ], spaces[:spendingSpaces].pluck(:spaceUid)
    assert_equal [ "x" ], spaces[:savingsGoals].pluck(:savingsGoalUid)
  end

  test "follows pagination links and drops repeated items" do
    first = feed_item(feedItemUid: "a")
    second = feed_item(feedItemUid: "b")
    stub_request(:get, "#{API}#{@feed_path}")
      .with(query: hash_including("minTransactionTimestamp"))
      .to_return(status: 200, body: { feedItems: [ first ], links: { next: "#{API}#{@feed_path}?cursor=2" } }.to_json)
    stub_request(:get, "#{API}#{@feed_path}")
      .with(query: { cursor: "2" })
      .to_return(status: 200, body: { feedItems: [ first, second ] }.to_json)

    items = @provider.feed_items(account_uid: ACCOUNT_UID, category_uid: CATEGORY_UID, since: Time.utc(2026, 1, 1), until_time: Time.utc(2026, 6, 1))

    assert_equal %w[a b], items.map { |item| item[:feedItemUid] }
  end

  test "sends the window as UTC ISO 8601" do
    stub = stub_request(:get, "#{API}#{@feed_path}")
      .with(query: { minTransactionTimestamp: "2026-01-01T00:00:00.000Z", maxTransactionTimestamp: "2026-06-01T10:30:00.000Z" })
      .to_return(status: 200, body: { feedItems: [] }.to_json)

    @provider.feed_items(account_uid: ACCOUNT_UID, category_uid: CATEGORY_UID, since: Time.utc(2026, 1, 1), until_time: Time.utc(2026, 6, 1, 10, 30))

    assert_requested stub
  end

  test "refuses a pagination link to another host" do
    stub_request(:get, "#{API}#{@feed_path}")
      .with(query: hash_including("minTransactionTimestamp"))
      .to_return(status: 200, body: { feedItems: [], links: { next: "https://evil.example/api/v2/feed" } }.to_json)

    error = assert_raises(Provider::Starling::Error) do
      @provider.feed_items(account_uid: ACCOUNT_UID, category_uid: CATEGORY_UID, since: Time.utc(2026, 1, 1))
    end
    assert_equal :invalid_pagination_link, error.error_type
  end

  test "stops a pagination loop" do
    stub_request(:get, "#{API}#{@feed_path}")
      .with(query: hash_including({}))
      .to_return(status: 200, body: { feedItems: [], links: { next: "?same=1" } }.to_json)

    error = assert_raises(Provider::Starling::Error) do
      @provider.feed_items(account_uid: ACCOUNT_UID, category_uid: CATEGORY_UID, since: Time.utc(2026, 1, 1))
    end
    assert_equal :pagination_loop, error.error_type
  end

  test "retries a short rate limit wait" do
    stub_request(:get, "#{API}/accounts").to_return(
      { status: 429, headers: { "Retry-After" => "2" } },
      { status: 200, body: { accounts: [ { accountUid: ACCOUNT_UID } ] }.to_json }
    )

    assert_equal 1, @provider.list_accounts.size
  end

  test "fails visibly on a long rate limit wait" do
    stub_request(:get, "#{API}/accounts").to_return(status: 429, headers: { "Retry-After" => "3600" })

    error = assert_raises(Provider::Starling::RateLimitError) { @provider.list_accounts }
    assert_equal :rate_limited, error.error_type
  end

  test "gives up when short rate limit waits keep coming" do
    stub_request(:get, "#{API}/accounts").to_return(status: 429, headers: { "Retry-After" => "1" })

    assert_raises(Provider::Starling::RateLimitError) { @provider.list_accounts }
    assert_requested :get, "#{API}/accounts", times: Provider::Starling::MAX_RATE_LIMIT_RETRIES + 1
  end

  test "maps authentication failures" do
    stub_request(:get, "#{API}/accounts").to_return(status: 401)

    assert_raises(Provider::Starling::AuthenticationError) { @provider.list_accounts }
  end

  test "error messages never include the response body" do
    stub_request(:get, "#{API}/accounts").to_return(status: 400, body: "Alice paid Bob 12.34")

    error = assert_raises(Provider::Starling::Error) { @provider.list_accounts }
    assert_no_match(/Alice/, error.message)
  end

  test "spaces requests below the rate limit" do
    stub_request(:get, "#{API}/accounts").to_return(status: 200, body: { accounts: [] }.to_json)
    @provider.unstub(:sleep)
    slept = []
    @provider.stubs(:sleep).with { |seconds| slept << seconds }

    2.times { @provider.list_accounts }

    assert_equal 1, slept.size
    assert_operator slept.first, :>, 0
    assert_operator slept.first, :<=, Provider::Starling::MIN_REQUEST_INTERVAL
  end
end
