# frozen_string_literal: true

# The Starling accounts a token can import, as plain hashes the account flow and the
# importer share: each current account (PRIMARY and ADDITIONAL) and, under it, its
# ACTIVE Spaces, which the API splits into spending Spaces and savings goals. Savings
# accounts and loans are left out.
#
# A current account's balance is totalEffectiveBalance (its own money plus every
# Space), falling back to effectiveBalance; StarlingAccount#reported_balance takes the
# linked Spaces back out. A Space's feed is read with its own uid as category.
class StarlingItem::AccountCatalog
  include StarlingAccount::DataHelpers

  SUPPORTED_ACCOUNT_TYPES = %w[PRIMARY ADDITIONAL].freeze
  SPACE_ACCOUNT_TYPE = "SPACE"
  SAVINGS_GOAL_ACCOUNT_TYPE = "SAVINGS_GOAL"

  attr_reader :errors

  def initialize(provider)
    @provider = provider
    @errors = []
  end

  def accounts
    @accounts ||= build
  end

  # True when a Space listing failed, so the catalog may be missing accounts.
  def incomplete?
    accounts
    errors.any?
  end

  private

    attr_reader :provider

    def build
      provider.list_accounts.flat_map do |account|
        next [] unless SUPPORTED_ACCOUNT_TYPES.include?(account[:accountType])

        [ current_account(account), *spaces_for(account) ]
      end
    end

    def current_account(account)
      balance = provider.get_balance(account_uid: account[:accountUid])
      reported = balance[:totalEffectiveBalance] || balance[:effectiveBalance]

      {
        id: account[:accountUid],
        name: account[:name].presence || "Starling",
        currency: account[:currency],
        account_type: account[:accountType],
        category_uid: account[:defaultCategory],
        parent_account_uid: nil,
        opened_at: account[:createdAt],
        balance: decimal_string(reported),
        raw: account.slice(:accountUid, :accountType, :defaultCategory, :currency, :createdAt, :name)
      }
    end

    def spaces_for(account)
      spaces = provider.get_spaces(account_uid: account[:accountUid])

      spending = active(spaces[:spendingSpaces]).map do |space|
        space_account(account, space, uid: space[:spaceUid], type: SPACE_ACCOUNT_TYPE, balance: space[:balance])
      end
      goals = active(spaces[:savingsGoals]).map do |goal|
        space_account(account, goal, uid: goal[:savingsGoalUid], type: SAVINGS_GOAL_ACCOUNT_TYPE, balance: goal[:totalSaved])
      end

      spending + goals
    rescue Provider::Starling::AuthenticationError, Provider::Starling::RateLimitError
      raise
    rescue Provider::Starling::Error => e
      errors << { account_uid: account[:accountUid], error_type: e.error_type }
      []
    end

    def active(spaces)
      Array(spaces).select { |space| space[:state] == "ACTIVE" }
    end

    def space_account(account, space, uid:, type:, balance:)
      {
        id: uid,
        name: "#{account[:name].presence || 'Starling'} - #{space[:name]}",
        currency: balance&.dig(:currency) || account[:currency],
        account_type: type,
        category_uid: uid,
        parent_account_uid: account[:accountUid],
        opened_at: account[:createdAt],
        balance: decimal_string(balance),
        raw: space.slice(:spaceUid, :savingsGoalUid, :name, :spendingSpaceType, :state, :balance, :totalSaved)
      }
    end

    def decimal_string(amount)
      minor_units_to_decimal(amount)&.to_s("F")
    end
end
