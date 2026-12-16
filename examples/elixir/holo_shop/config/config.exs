import Config

# A Hologram page only: no assets of its own, and no database.
config :holo_shop, HoloShopWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: 4060],
  server: true,
  secret_key_base: String.duplicate("demo-only-not-a-secret-", 4),
  pubsub_server: HoloShop.PubSub,
  render_errors: [formats: [html: HoloShopWeb.ErrorHTML], layout: false]

config :phoenix, :json_library, Jason
config :logger, level: :warning
