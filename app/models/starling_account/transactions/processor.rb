# frozen_string_literal: true

# Turns the feed items stored on a StarlingAccount into entries.
#
# Only SETTLED and PENDING items are imported. Starling's other statuses (declined,
# reversed, refunded, upcoming, retrying, account check) are not.
#
# INTERNAL_TRANSFER items move money between a current account and its Spaces. They are
# imported, as funds_movement, only when the other side is a Space linked to its own
# Sure account (a Space's own feed always imports them), so Sure's transfer matcher can
# pair the two legs. A transfer to or from an unlinked Space stays inside the current
# account's balance and is skipped.
#
# A round-up is not an item of its own on the current account's feed: it is a roundUp
# attached to the card payment, while the Space's feed does list the money arriving. For
# a linked Space the missing outgoing leg is therefore created from the payment.
class StarlingAccount::Transactions::Processor
  include StarlingAccount::DataHelpers

  IMPORTED_STATUSES = %w[SETTLED PENDING].freeze
  # Statuses that retract an item an earlier sync may have imported as pending.
  RETRACTED_STATUSES = %w[DECLINED UPCOMING_CANCELLED REVERSED].freeze
  TRANSFER_SOURCE = "INTERNAL_TRANSFER"
  UNNAMED = "Starling transaction"

  attr_reader :starling_account

  def initialize(starling_account)
    @starling_account = starling_account
  end

  def process
    items = starling_account.raw_transactions_payload.presence || []
    result = { success: true, total: items.size, imported: 0, skipped: 0, failed: 0, errors: [] }

    items.each_with_index do |item, index|
      outcome = process_item(item.with_indifferent_access)
      outcome == :skipped ? result[:skipped] += 1 : result[:imported] += 1
    rescue => e
      result[:failed] += 1
      result[:errors] << { index: index, transaction_id: item.try(:[], "feedItemUid"), error: "#{e.class}: #{e.message}" }
      Rails.logger.error "StarlingAccount::Transactions::Processor - #{e.class} on account #{starling_account.id}"
    end

    result[:success] = result[:failed].zero?
    result
  end

  private

    def account
      @account ||= starling_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def process_item(data)
      return :skipped unless account.present?

      status = data[:status]
      if RETRACTED_STATUSES.include?(status)
        retract_pending(data[:feedItemUid])
        return :skipped
      end

      return :skipped unless IMPORTED_STATUSES.include?(status)
      return :skipped if status == "PENDING" && !include_pending?
      return :skipped if transfer?(data) && !import_transfer?(data)

      external_id = data[:feedItemUid].to_s
      raise ArgumentError, "feed item has no uid" if external_id.blank?

      amount = signed_amount(data)
      raise ArgumentError, "feed item has no amount" if amount.nil?

      date = date_for(data)
      raise ArgumentError, "feed item has no usable date" if date.nil?

      import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: data.dig(:amount, :currency).presence || account.currency,
        date: date,
        name: name_for(data),
        source: "starling",
        kind: transfer?(data) ? "funds_movement" : nil,
        extra: extra_for(data),
        replace_extra_namespaces: [ "starling" ]
      )
      import_round_up(data)
    end

    def import_round_up(data)
      round_up = data[:roundUp]
      return if round_up.blank? || data[:status] != "SETTLED"
      return unless linked_space_uids.include?(round_up[:goalCategoryUid].to_s)

      amount = minor_units_to_decimal(round_up[:amount])
      date = date_for(data)
      return if amount.nil? || amount.zero? || date.nil?

      import_adapter.import_transaction(
        external_id: "#{data[:feedItemUid]}:round_up",
        amount: amount.abs,
        currency: round_up.dig(:amount, :currency).presence || account.currency,
        date: date,
        name: I18n.t("starling_items.round_up_name", name: name_for(data)).first(255),
        source: "starling",
        kind: "funds_movement",
        extra: { "starling" => { "round_up_for" => data[:feedItemUid], "pending" => false } },
        replace_extra_namespaces: [ "starling" ]
      )
    end

    # The day the transaction was made, as the Starling app shows it. That is also when it
    # leaves the balance; a card payment can settle days later.
    def date_for(data)
      parse_date(data[:transactionTime].presence || data[:settlementTime], family: account.family)
    end

    # Sure's convention: positive is money out, negative is money in.
    def signed_amount(data)
      value = minor_units_to_decimal(data[:amount])
      return nil if value.nil?

      data[:direction] == "IN" ? -value.abs : value.abs
    end

    def name_for(data)
      (data[:counterPartyName].presence || data[:reference].presence || UNNAMED).to_s[0..254]
    end

    def transfer?(data)
      data[:source] == TRANSFER_SOURCE
    end

    def import_transfer?(data)
      return true if starling_account.space?

      linked_space_uids.include?(data[:counterPartyUid].to_s)
    end

    def linked_space_uids
      @linked_space_uids ||= starling_account.spaces.with_linked.pluck(:category_uid)
    end

    def include_pending?
      Rails.configuration.x.starling.include_pending
    end

    def extra_for(data)
      fx_from, fx_amount = foreign_amount(data)

      {
        "starling" => {
          "feed_item_uid" => data[:feedItemUid],
          "pending" => data[:status] == "PENDING",
          "status" => data[:status],
          "source" => data[:source],
          "reference" => data[:reference].presence,
          "spending_category" => data[:spendingCategory].presence,
          "exchange_rate" => data[:exchangeRate],
          "fx_from" => fx_from,
          "fx_amount" => fx_amount
        }.compact
      }
    end

    # The currency and amount the payment was made in, when it differs from the account's.
    def foreign_amount(data)
      source = data[:sourceAmount]
      return [ nil, nil ] if source.blank?

      currency = source[:currency].to_s
      return [ nil, nil ] if currency.blank? || currency == data.dig(:amount, :currency)

      [ currency, minor_units_to_decimal(source)&.abs&.to_s("F") ]
    end

    # A pending item Starling later declines or reverses leaves no settled twin, so the
    # entry an earlier sync created for it is removed, unless the user has touched it.
    def retract_pending(external_id)
      entry = account.entries.find_by(external_id: external_id.to_s, source: "starling")
      return unless entry&.entryable.is_a?(Transaction) && entry.entryable.pending?
      return if entry.user_modified? || entry.excluded?

      entry.destroy!
    end
end
