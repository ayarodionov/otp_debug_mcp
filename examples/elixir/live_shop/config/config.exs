import Config

# A LiveView dashboard only: no asset build or database.
config :live_shop, LiveShopWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: 4050],
  server: true,
  secret_key_base: String.duplicate("demo-only-not-a-secret-", 4),
  live_view: [signing_salt: "demo-only"],
  pubsub_server: LiveShop.PubSub

# What a new Phoenix app has in config/dev.exs: in the browser, the page's
# HTML says which process, and which line of which template, it came from.
config :phoenix_live_view,
  debug_attributes: true,
  debug_heex_annotations: true

config :phoenix, :json_library, Jason
config :logger, level: :warning
