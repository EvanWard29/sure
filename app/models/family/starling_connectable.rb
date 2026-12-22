module Family::StarlingConnectable
  extend ActiveSupport::Concern

  included do
    has_many :starling_items, dependent: :destroy
  end

  def can_connect_starling?
    # Families can configure their own Starling credentials
    true
  end

  def create_starling_item!(api_key:, item_name: nil)
    starling_item = starling_items.create!(
      name: item_name.presence || "Starling Connection",
      api_key: api_key
    )

    starling_item.sync_later

    starling_item
  end

  def has_starling_credentials?
    starling_items.where.not(api_key: nil).exists?
  end
end
