# Starling integration runtime configuration.
Rails.application.configure do
  # Whether PENDING feed items are imported and shown with a "Pending" badge.
  # Default: true. Set STARLING_INCLUDE_PENDING=0 to import only settled items.
  config.x.starling.include_pending = !ENV["STARLING_INCLUDE_PENDING"].to_s.strip.downcase.in?(%w[0 false no])
end
