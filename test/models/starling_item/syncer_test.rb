# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/starling_test_helper").to_s

class StarlingItem::SyncerTest < ActiveSupport::TestCase
  include StarlingTestHelper

  setup do
    @item = create_starling_item(families(:dylan_family))
    @sync = @item.syncs.create!
  end

  test "says when Starling's request limit stopped the sync" do
    assert_sync_fails_with "starling_items.syncer.rate_limited", Provider::Starling::RateLimitError.new("limited", :rate_limited)
  end

  test "says when the token is rejected" do
    assert_sync_fails_with "starling_items.syncer.credentials_invalid", Provider::Starling::AuthenticationError.new("no", :unauthorized)
  end

  private

    def assert_sync_fails_with(key, error)
      @item.stubs(:import_latest_starling_data).raises(error)

      raised = assert_raises(ProviderItem::Syncer::SafeSyncError) { StarlingItem::Syncer.new(@item).perform_sync(@sync) }

      assert_equal I18n.t(key), raised.message
    end
end
