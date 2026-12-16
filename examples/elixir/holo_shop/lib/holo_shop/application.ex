defmodule HoloShop.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Phoenix.PubSub, name: HoloShop.PubSub},
      HoloShopWeb.Endpoint,
      HoloShop.Stock
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: HoloShop.Supervisor)
  end

  @doc "The sale's shoppers, simulated (see HoloShop.Shoppers)."
  def traffic, do: HoloShop.Shoppers.start("http://127.0.0.1:4060")
end
