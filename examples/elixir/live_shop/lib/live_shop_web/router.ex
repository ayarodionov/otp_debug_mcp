defmodule LiveShopWeb.Router do
  use Phoenix.Router
  import Phoenix.Controller, only: [put_root_layout: 2]
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:fetch_session)
    plug(:put_root_layout, html: {LiveShopWeb.Layouts, :root})
  end

  scope "/", LiveShopWeb do
    pipe_through(:browser)
    live("/", OrdersLive)
  end
end
