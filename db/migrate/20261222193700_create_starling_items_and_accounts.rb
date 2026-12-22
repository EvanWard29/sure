# frozen_string_literal: true

class CreateStarlingItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    # Create provider items table (stores per-family connection credentials)
    create_table :starling_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name

      # Institution metadata
      t.string :institution_id
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color

      # Status and lifecycle
      t.string :status, default: "good"
      t.boolean :scheduled_for_deletion, default: false
      t.boolean :pending_account_setup, default: false

      # Sync settings
      t.datetime :sync_start_date

      # Raw data storage
      t.jsonb :raw_payload
      t.jsonb :raw_institution_payload

      # Provider-specific credential fields
      t.text :api_key

      t.timestamps
    end

    add_index :starling_items, :status

    # Create provider accounts table (stores individual account data from provider)
    create_table :starling_accounts, id: :uuid do |t|
      t.references :starling_item, null: false, foreign_key: true, type: :uuid

      # Account identification
      t.string :name
      t.string :account_id
      t.string :account_number

      # Account details
      t.string :currency
      t.decimal :current_balance, precision: 19, scale: 4
      t.string :account_status
      t.string :account_type
      t.string :provider

      # Starling feed identity. category_uid is the feed to read: an account's
      # defaultCategory, or a Space's own uid. parent_account_uid is set for Spaces.
      t.string :category_uid
      t.string :parent_account_uid
      t.datetime :opened_at
      # Upper bound of the last feed window imported without error; the next sync resumes from it.
      t.datetime :synced_through

      # Metadata and raw data
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload

      # Sync settings
      t.date :sync_start_date

      t.timestamps
    end

    # Unique per item: two connections can see the same provider account.
    add_index :starling_accounts,
              [ :starling_item_id, :account_id ],
              unique: true,
              name: "index_starling_accounts_on_item_and_account_id"
  end
end
