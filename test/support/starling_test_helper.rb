# frozen_string_literal: true

# Builders for Starling data shaped from Starling's OpenAPI spec. Everything is
# synthetic: no real tokens, accounts or transactions.
module StarlingTestHelper
  ACCOUNT_UID = "11111111-1111-4111-8111-111111111111"
  CATEGORY_UID = "22222222-2222-4222-8222-222222222222"
  SPACE_UID = "33333333-3333-4333-8333-333333333333"
  API = "https://api.starlingbank.com/api/v2"

  def create_starling_item(family, **attrs)
    StarlingItem.create!({ family: family, name: "Starling", api_key: "test-token" }.merge(attrs))
  end

  # A StarlingAccount; pass `linked: true` to give it a Sure Depository account.
  def create_starling_account(item, id: ACCOUNT_UID, name: "Personal", balance: "1000.00", parent: nil, category_uid: nil, linked: false, **attrs)
    starling_account = item.starling_accounts.create!({
      account_id: id,
      name: name,
      currency: "GBP",
      current_balance: BigDecimal(balance),
      account_type: parent ? "SPACE" : "PRIMARY",
      category_uid: category_uid || (parent ? id : CATEGORY_UID),
      parent_account_uid: parent
    }.merge(attrs))

    if linked
      account = item.family.accounts.create!(name: name, balance: 0, currency: "GBP", accountable: Depository.new)
      starling_account.ensure_account_provider!(account)
    end

    starling_account
  end

  def feed_item(overrides = {})
    {
      feedItemUid: SecureRandom.uuid,
      categoryUid: CATEGORY_UID,
      amount: { currency: "GBP", minorUnits: 1234 },
      direction: "OUT",
      transactionTime: "2026-06-01T12:00:00.000Z",
      settlementTime: "2026-06-02T12:00:00.000Z",
      source: "MASTER_CARD",
      status: "SETTLED",
      counterPartyType: "MERCHANT",
      counterPartyName: "Corner Shop",
      reference: "Groceries",
      spendingCategory: "GROCERIES"
    }.merge(overrides)
  end

  def money(minor_units, currency = "GBP")
    { currency: currency, minorUnits: minor_units }
  end

  def stub_starling_json(path, body, query: nil, status: 200, headers: {})
    request = stub_request(:get, "#{API}#{path}")
    request = request.with(query: query) if query
    request.to_return(
      status: status,
      body: body.to_json,
      headers: { "Content-Type" => "application/json" }.merge(headers)
    )
  end
end
