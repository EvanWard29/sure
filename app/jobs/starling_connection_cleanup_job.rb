# frozen_string_literal: true

class StarlingConnectionCleanupJob < ApplicationJob
  queue_as :default

  def perform(starling_item_id:, account_id:)
    Rails.logger.info(
      "StarlingConnectionCleanupJob - Cleaning up for former account #{account_id}"
    )

    starling_item = StarlingItem.find_by(id: starling_item_id)
    return unless starling_item

    # For banking providers, cleanup is typically simpler since there's no
    # separate authorization concept - the item itself holds the credentials.
    # Override this method if your provider needs specific cleanup logic.

    Rails.logger.info("StarlingConnectionCleanupJob - Cleanup complete for account #{account_id}")
  rescue => e
    Rails.logger.warn(
      "StarlingConnectionCleanupJob - Failed: #{e.class} - #{e.message}"
    )
    # Don't raise - cleanup failures shouldn't block other operations
  end
end
