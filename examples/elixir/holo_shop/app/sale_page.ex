defmodule HoloShop.SalePage do
  use Hologram.Page

  route "/"

  layout HoloShop.Layout

  state :items, :list, default: []

  def init(_params, component, server) do
    {component, put_subscription(server, {:sale, "winter"})}
  end

  def template do
    ~HOLO"""
    <h1>Winter sale</h1>
    <ul>
      {%for item <- @items}
        <li>{item.name}: {item.left} left at {item.price}</li>
      {/for}
    </ul>
    """
  end

  def action(:stock_changed, %{items: items}, component) do
    put_state(component, :items, items)
  end
end
