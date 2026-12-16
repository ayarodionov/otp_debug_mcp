defmodule HoloShop.Stock do
  @moduledoc """
  The winter sale's stock: 60 products whose counts go down as they
  sell, sent to every open sale page ten times a second.
  """
  use GenServer

  @every_ms 100

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    items =
      for n <- 1..60 do
        %{
          sku: "WS-#{1000 + n}",
          name: "Winter item #{n}",
          left: 500,
          price: "#{19 + rem(n * 7, 80)}.99"
        }
      end

    :timer.send_interval(@every_ms, :tick)
    {:ok, items}
  end

  @impl true
  def handle_info(:tick, items) do
    items =
      Enum.map(items, fn item ->
        sold = if :rand.uniform(4) == 1, do: 1, else: 0
        %{item | left: max(item.left - sold, 0)}
      end)

    Hologram.Realtime.broadcast_action({:sale, "winter"}, :stock_changed, items: items)
    {:noreply, items}
  end
end
