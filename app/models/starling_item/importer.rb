# frozen_string_literal: true

# Imports a Starling token's accounts and, for the linked ones, their feeds.
#
# A feed is read in windows from where the last sync got to, and every window's items
# are stored before the next is requested. A rate limit that fails the sync part-way
# therefore keeps what it fetched, and the next sync resumes from there.
class StarlingItem::Importer
  include SyncStats::Collector
  include StarlingAccount::DataHelpers

  # Each request covers at most this much time, so a long backfill saves as it goes.
  WINDOW = 90.days
  # Items can change after they are first seen (pending settles), so a sync re-reads
  # this far behind where the previous one finished.
  OVERLAP = 7.days
  # An item can stay pending for longer than OVERLAP. The feed is filtered by transaction
  # time, so a sync reaches back to the oldest pending item, up to this far, to see it settle.
  MAX_PENDING_LOOKBACK = 90.days
  # Used when Starling reports no creation date for an account.
  FALLBACK_HISTORY = 5.years

  attr_reader :starling_item, :starling_provider, :sync_start_date

  # sync_start_date: an explicit window start (the sync's). It can only make a sync read
  # further back: starting later than the last one finished would leave a gap.
  def initialize(starling_item, starling_provider:, sync_start_date: nil)
    @starling_item = starling_item
    @starling_provider = starling_provider
    @sync_start_date = sync_start_date
  end

  class CredentialsError < StandardError; end

  def import
    Rails.logger.info "StarlingItem::Importer - Starting import for item #{starling_item.id}"

    raise CredentialsError, "No Starling credentials configured for item #{starling_item.id}" unless starling_item.starling_credentials

    import_accounts

    # Current accounts first: a Space's feed is read after the account it sits under.
    linked_accounts = starling_item.linked_starling_accounts.to_a.sort_by { |account| account.space? ? 1 : 0 }
    linked_accounts.each { |starling_account| import_transactions(starling_account) }

    stats["api_requests"] = starling_provider.request_count
    starling_item.upsert_starling_snapshot!(stats)

    accounts_failed = stats.fetch("accounts_skipped", 0)
    transactions_failed = stats.fetch("transactions_failed", 0)
    healthy = accounts_failed.zero? && transactions_failed.zero?
    starling_item.update!(status: :good) if healthy && starling_item.requires_update?

    # ProviderItem::Syncer reads this Hash: anything else counts as a failed import.
    { success: healthy, accounts_failed: accounts_failed, transactions_failed: transactions_failed }
  rescue Provider::Starling::AuthenticationError
    starling_item.update!(status: :requires_update)
    raise
  end

  private

    def stats
      @stats ||= {}
    end

    def import_accounts
      catalog = StarlingItem::AccountCatalog.new(starling_provider)
      accounts_data = catalog.accounts

      stats["total_accounts"] = accounts_data.size
      catalog.errors.each do |error|
        stats["accounts_skipped"] = stats.fetch("accounts_skipped", 0) + 1
        record_error("Could not list Spaces (#{error[:error_type]})", account_uid: error[:account_uid])
      end

      upstream_ids = []
      accounts_data.each do |account_data|
        starling_account = starling_item.starling_accounts.find_or_initialize_by(account_id: account_data[:id].to_s)
        starling_account.upsert_from_starling!(account_data)
        upstream_ids << starling_account.account_id
        stats["accounts_imported"] = stats.fetch("accounts_imported", 0) + 1
      rescue ActiveRecord::ActiveRecordError => e
        stats["accounts_skipped"] = stats.fetch("accounts_skipped", 0) + 1
        record_error(e.class.name, account_uid: account_data[:id])
      end

      prune_removed_accounts(upstream_ids) unless catalog.incomplete?
    end

    def import_transactions(starling_account)
      since = window_start(starling_account)
      finish = Time.current

      while since < finish
        window_end = [ since + WINDOW, finish ].min
        items = starling_provider.feed_items(
          account_uid: feed_account_uid(starling_account),
          category_uid: starling_account.category_uid.presence || starling_account.account_id,
          since: since,
          until_time: window_end
        )

        merged = merge_transactions(starling_account.raw_transactions_payload || [], items)
        starling_account.update!(raw_transactions_payload: merged, synced_through: window_end)
        stats["transactions_found"] = stats.fetch("transactions_found", 0) + items.size
        since = window_end
      end
    rescue Provider::Starling::AuthenticationError
      raise
    rescue Provider::Starling::RateLimitError
      record_error("Rate limited; the next sync resumes", account_id: starling_account.id)
      raise
    rescue Provider::Starling::Error => e
      stats["transactions_failed"] = stats.fetch("transactions_failed", 0) + 1
      record_error("Transactions fetch failed (#{e.error_type})", account_id: starling_account.id)
    end

    # A Space's feed is requested under the account it sits in.
    def feed_account_uid(starling_account)
      starling_account.parent_account_uid.presence || starling_account.account_id
    end

    def window_start(starling_account)
      opened_at = starling_account.opened_at || FALLBACK_HISTORY.ago
      start = [ resume_from(starling_account) || opened_at, sync_start_date&.in_time_zone ].compact.min

      # The user's own start dates limit how much history is imported.
      [ start, opened_at, starling_account.sync_start_date&.in_time_zone, starling_item.sync_start_date ].compact.max.utc
    end

    def resume_from(starling_account)
      return unless starling_account.synced_through

      overlap_start = starling_account.synced_through - OVERLAP
      pending_start = oldest_pending_time(starling_account)
      return overlap_start unless pending_start

      [ overlap_start, [ pending_start, MAX_PENDING_LOOKBACK.ago ].max ].min
    end

    def oldest_pending_time(starling_account)
      Array(starling_account.raw_transactions_payload)
        .select { |item| item["status"] == "PENDING" }
        .filter_map { |item| Time.zone.parse(item["transactionTime"].to_s) }
        .min
    end

    def merge_transactions(existing, new_items)
      by_uid = {}
      existing.each { |item| by_uid[item.with_indifferent_access[:feedItemUid]] = item }
      new_items.each { |item| by_uid[item[:feedItemUid]] = item.deep_stringify_keys }
      by_uid.values
    end

    # Unlinked accounts that Starling no longer reports. A linked one keeps its entries
    # and link, and simply stops updating.
    def prune_removed_accounts(upstream_ids)
      return if upstream_ids.empty?

      removed = starling_item.unlinked_starling_accounts.where.not(account_id: upstream_ids)
      removed.destroy_all if removed.any?
    end

    # Messages carry no payload data: transactions and balances are personal.
    def record_error(message, **context)
      stats["errors"] ||= []
      stats["errors"] << { message: message, context: context.to_s, timestamp: Time.current.iso8601 }

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: message,
        source: self.class.name,
        provider_key: "starling",
        family: starling_item.family,
        metadata: { starling_item_id: starling_item.id }.merge(context)
      )
    end
end
