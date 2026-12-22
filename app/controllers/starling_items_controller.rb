# frozen_string_literal: true

# Starling's connections, served by ProviderItemsController through the
# provider_items route concern: managing them, linking their accounts and setting
# those accounts up.
class StarlingItemsController < ProviderItemsController
  private

    def item_params
      permitted = params.require(:starling_item).permit(:name, :sync_start_date, :api_key)
      # A blank secret on an edit keeps the stored one.
      permitted.delete(:api_key) if @starling_item&.persisted? && permitted[:api_key].blank?
      permitted
    end
end
