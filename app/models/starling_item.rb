# frozen_string_literal: true

# A family's connection to Starling. ProviderItem supplies syncing (through
# ProviderItem::Syncer, which calls #import_latest_starling_data, #process_accounts
# and #schedule_account_syncs) and unlinking.
class StarlingItem < ProviderItem
  include Provided, Encryptable, DestroyableLater, ProviderDisconnectable

  # Set to true once this provider implements removal of the data it imported, so
  # a client may disconnect with disposition "discard". Left false until then:
  # the capability is advertised to API clients, and claiming it without the
  # implementation would tell a family their data was deleted when it was not.
  # ProviderItem::Unlinking#unlink_all! always retains; see Financekit::Purge for
  # the worked example of a discard.
  self.supports_discard = false

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  # Encrypt sensitive credentials and raw provider payloads if ActiveRecord
  # encryption is configured
  if encryption_ready?
    encrypts :api_key, deterministic: true
    encrypts :raw_payload
    encrypts :raw_institution_payload
  end

  validates :name, presence: true
  validates :api_key, presence: true, on: :create

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :starling_accounts, dependent: :destroy
  has_many :accounts, through: :starling_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  # Family::Syncer discovers provider items reflectively and calls `syncable` on every
  # `*_items` association whose model includes Syncable. Omitting this scope breaks the
  # whole nightly family sync, not just this provider.
  scope :syncable, -> { active }
  # The connections the account flow can list accounts from.
  scope :with_credentials, -> { where.not(api_key: [ nil, *BLANK_TOKEN_SENTINELS ]) }


  # The family's credentialed connection with this id, or its only one when no id is given.
  def self.resolve_for(family:, starling_item_id: nil)
    normalized_id = starling_item_id.to_s.strip.presence

    if normalized_id.present?
      return family.starling_items.active.with_credentials.find_by(id: normalized_id)
    end

    credentialed_items = family.starling_items.active.with_credentials.ordered
    credentialed_items.first if credentialed_items.one?
  end

  # Import data from provider API
  def import_latest_starling_data(sync_start_date: nil)
    provider = starling_provider
    unless provider
      Rails.logger.error "StarlingItem #{id} - Cannot import: provider is not configured"
      raise StandardError, I18n.t("starling_items.errors.provider_not_configured")
    end

    StarlingItem::Importer.new(self, starling_provider: provider, sync_start_date: sync_start_date).import
  rescue => e
    Rails.logger.error "StarlingItem #{id} - Failed to import data: #{e.message}"
    raise
  end

  # Process linked accounts after data import
  def process_accounts
    return [] if starling_accounts.empty?

    results = []
    linked_starling_accounts.includes(account_provider: :account).each do |starling_account|
      begin
        result = StarlingAccount::Processor.new(starling_account).process
        results << { starling_account_id: starling_account.id, success: true, result: result }
      rescue => e
        Rails.logger.error "StarlingItem #{id} - Failed to process account #{starling_account.id}: #{e.message}"
        results << { starling_account_id: starling_account.id, success: false, error: e.message }
      end
    end

    results
  end

  # Schedule sync jobs for all linked accounts
  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    return [] if accounts.empty?

    results = []
    accounts.visible.each do |account|
      begin
        account.sync_later(
          parent_sync: parent_sync,
          window_start_date: window_start_date,
          window_end_date: window_end_date
        )
        results << { account_id: account.id, success: true }
      rescue => e
        Rails.logger.error "StarlingItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}"
        results << { account_id: account.id, success: false, error: e.message }
      end
    end

    results
  end

  # Sync statistics of the last import. Transactions live on the accounts, so the
  # item snapshot holds no personal data.
  def upsert_starling_snapshot!(snapshot)
    update!(raw_payload: snapshot)
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  # Linked accounts (have AccountProvider association)
  def linked_starling_accounts
    starling_accounts.joins(:account_provider)
  end

  # Unlinked accounts (no AccountProvider association)
  def unlinked_starling_accounts
    starling_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
  end

  def sync_status_summary
    total_accounts = total_accounts_count
    linked_count = linked_accounts_count
    unlinked_count = unlinked_accounts_count

    if total_accounts == 0
      I18n.t("starling_items.sync_status.no_accounts")
    elsif unlinked_count == 0
      I18n.t("starling_items.sync_status.synced", count: linked_count)
    else
      I18n.t("starling_items.sync_status.synced_with_setup", linked: linked_count, unlinked: unlinked_count)
    end
  end

  def linked_accounts_count
    starling_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    starling_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    starling_accounts.count
  end

  def institution_display_name
    institution_name.presence || institution_domain.presence || name
  end

  def connected_institutions
    starling_accounts.includes(:account)
                  .where.not(institution_metadata: nil)
                  .map { |acc| acc.institution_metadata }
                  .uniq { |inst| inst["name"] || inst["institution_name"] }
  end

  def institution_summary
    institutions = connected_institutions
    case institutions.count
    when 0
      I18n.t("starling_items.institution_summary.none")
    else
      I18n.t("starling_items.institution_summary.count", count: institutions.count)
    end
  end

  def credentials_configured?
    api_key.present?
  end
end
