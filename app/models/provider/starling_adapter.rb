class Provider::StarlingAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  # Register this adapter with the factory
  Provider::Factory.register("StarlingAccount", self)
  declares_connection key: "starling", name: "Starling", panel: true,
                      metadata: { region: "UK", kinds: %w[Bank], maturity: :alpha, logo_text: "ST", logo_color: "#6935d3", domain: "starlingbank.com" },
                      lists: {
                        settings_page: %i[active ordered],
                        settings_panel: ->(items) { items.active.ordered.includes(:syncs, :starling_accounts) }
                      }

  # Define which account types this provider supports
  def self.supported_account_types
    # Current accounts and Spaces
    %w[Depository]
  end

  # One configuration per connection: each Starling token sees only its own accounts.
  def self.connection_configs(family:)
    return [] unless family.can_connect_starling?

    starling_items = family.starling_items.active.with_credentials.ordered.to_a
    return [ connection_config_for(nil) ] if starling_items.empty?

    starling_items.map { |starling_item| connection_config_for(starling_item) }
  end

  def self.connection_config_for(starling_item)
    routes = Rails.application.routes.url_helpers
    item_params = starling_item ? { starling_item_id: starling_item.id } : {}

    {
      key: starling_item ? "starling_#{starling_item.id}" : "starling",
      name: starling_item ? I18n.t("starling_items.provider_connection.name", name: starling_item.name) : I18n.t("starling_items.provider_connection.default_name"),
      description: starling_item ? I18n.t("starling_items.provider_connection.description", name: starling_item.name) : I18n.t("starling_items.provider_connection.default_description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        routes.select_accounts_starling_items_path(item_params.merge(accountable_type: accountable_type, return_to: return_to))
      },
      existing_account_path: ->(account_id) {
        routes.select_existing_account_starling_items_path(item_params.merge(account_id: account_id))
      }
    }
  end
  private_class_method :connection_config_for

  def provider_name
    "starling"
  end

  # Build a Starling provider instance with family-specific credentials
  # @param family [Family] The family to get credentials for (required)
  # @return [Provider::Starling, nil] Returns nil if credentials are not configured
  def self.build_provider(family: nil, starling_item_id: nil)
    return nil unless family.present?

    starling_item = StarlingItem.resolve_for(family: family, starling_item_id: starling_item_id)
    return nil unless starling_item&.credentials_configured?

    Provider::Starling.new(api_key: starling_item.api_key)
  end

  def sync_path
    Rails.application.routes.url_helpers.sync_starling_item_path(item)
  end

  def item
    provider_account.starling_item
  end


  def institution_domain
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    domain = metadata["domain"]
    url = metadata["url"]

    # Derive domain from URL if missing
    if domain.blank? && url.present?
      begin
        domain = URI.parse(url).host&.gsub(/^www\./, "")
      rescue URI::InvalidURIError
        Rails.logger.warn("Invalid institution URL for Starling account #{provider_account.id}: #{url}")
      end
    end

    domain
  end

  def institution_name
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    metadata["name"] || item&.institution_name
  end

  def institution_url
    metadata = provider_account.institution_metadata
    return nil unless metadata.present?

    metadata["url"] || item&.institution_url
  end

  def institution_color
    item&.institution_color
  end
end
