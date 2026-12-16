defmodule HoloShopWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :holo_shop

  plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Jason)
  plug(Plug.Session, store: :cookie, key: "_holo_shop", signing_salt: "demo-only")
  plug(Hologram.Router)
end

defmodule HoloShopWeb.ErrorHTML do
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end
