# frozen_string_literal: true

module StarlingItemsHelper
  # Each account or Space from Starling as a row in the selection dialogs.
  def starling_account_options(accounts)
    accounts.map do |account|
      data = account.with_indifferent_access
      kind = { "SPACE" => "space", "SAVINGS_GOAL" => "savings_goal" }.fetch(data[:account_type], "current_account")

      ProviderItem::AccountSelectionComponent::Option.new(
        id: data[:id],
        name: StarlingAccount.name_for(data),
        metadata: [ StarlingAccount.currency_for(data), t("starling_items.account_metadata.#{kind}") ].join(" • ")
      )
    end
  end

  # Current accounts start as checking accounts; Spaces start skipped, so each one is
  # an explicit choice (a linked Space is taken out of its account's balance).
  def starling_account_setup_defaults(starling_accounts)
    starling_accounts.to_h do |starling_account|
      account_type = starling_account.space? ? "skip" : "Depository"
      [ starling_account.id, { account_type: account_type, depository_subtype: starling_account.savings_goal? ? "savings" : "checking" } ]
    end
  end
end
