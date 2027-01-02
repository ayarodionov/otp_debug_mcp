defmodule LiveShopWeb.Layouts do
  @moduledoc "The page around the dashboard, which connects its LiveView in a browser."
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <title>Orders</title>
        <script src="/js/phoenix/phoenix.min.js">
        </script>
        <script src="/js/live_view/phoenix_live_view.min.js">
        </script>
      </head>
      <body>
        {@inner_content}
        <script>
          new LiveView.LiveSocket("/live", Phoenix.Socket).connect()
        </script>
      </body>
    </html>
    """
  end
end
