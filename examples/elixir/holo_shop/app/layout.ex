defmodule HoloShop.Layout do
  use Hologram.Component

  alias Hologram.UI.Runtime

  def template do
    ~HOLO"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <title>Winter sale</title>
        <Runtime />
      </head>
      <body>
        <slot />
      </body>
    </html>
    """
  end
end
