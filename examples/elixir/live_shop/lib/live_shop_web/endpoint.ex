defmodule LiveShopWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :live_shop

  socket("/live", Phoenix.LiveView.Socket)

  # Phoenix's and LiveView's own JavaScript, as their packages ship it.
  plug(Plug.Static, at: "/js/phoenix", from: {:phoenix, "priv/static"}, only: ["phoenix.min.js"])

  plug(Plug.Static,
    at: "/js/live_view",
    from: {:phoenix_live_view, "priv/static"},
    only: ["phoenix_live_view.min.js"]
  )

  plug(Plug.Session, store: :cookie, key: "_live_shop", signing_salt: "demo-only")
  plug(LiveShopWeb.Router)
end
