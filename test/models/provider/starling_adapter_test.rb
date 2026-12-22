# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class Provider::StarlingAdapterTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup { @family = families(:dylan_family) }

  test "builds a provider from the family's credentialed connection" do
    create_starling_item(@family)

    assert_instance_of Provider::Starling, Provider::StarlingAdapter.build_provider(family: @family)
  end

  test "builds no provider without a connection" do
    assert_nil Provider::StarlingAdapter.build_provider(family: @family)
  end

  test "is listed in the provider registry with a logo domain" do
    assert_equal "starlingbank.com", Provider::Metadata.for(:starling)[:domain]
  end

  test "pending state is supported" do
    assert_includes Transaction::PENDING_PROVIDERS, "starling"
  end

  test "offers each connection separately so accounts can be linked with several tokens" do
    items = [ create_starling_item(@family, name: "Mine"), create_starling_item(@family, name: "Joint", api_key: "other-token") ]

    configs = Provider::StarlingAdapter.connection_configs(family: @family)

    assert_equal items.map { |item| "starling_#{item.id}" }.sort, configs.pluck(:key).sort
    configs.each do |config|
      id = config[:key].delete_prefix("starling_")
      assert_includes config[:new_account_path].call("Depository", nil), "starling_item_id=#{id}"
      assert_includes config[:existing_account_path].call("account-id"), "starling_item_id=#{id}"
    end
  end
end
