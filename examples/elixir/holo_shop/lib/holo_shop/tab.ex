defmodule HoloShop.Tab do
  @moduledoc """
  Just enough of a browser tab for a Hologram page: the page over HTTP,
  then the handshake that hands back the page's signed subscriptions,
  then the server-sent event stream, on a socket of its own so that a tab
  can read it at whatever pace it likes. `open/1` returns the socket,
  passive: what the server sends waits until the tab reads it.
  """

  def open(base) do
    %URI{host: host, port: port} = URI.parse(base)

    {:ok, {{_, 200, _}, headers, html}} =
      :httpc.request(:get, {~c"#{base}/", [{~c"connection", ~c"close"}]}, [],
        body_format: :binary
      )

    cookie =
      for(
        {~c"set-cookie", value} <- headers,
        do: value |> List.to_string() |> String.split(";") |> hd()
      )
      |> Enum.join("; ")

    [_, boot] = Regex.run(~r'<script[^>]* id="hologram-boot-data"[^>]*>(.*?)</script>'s, html)
    boot = Jason.decode!(boot)
    instance_id = boot["instanceId"]

    # The receipts the page signed for its subscriptions: tokens in the
    # serialized {channel, cid, token} triples.
    [4, %{"d" => triples}] = boot["subReceiptAdds"]
    receipts = for %{"d" => [_channel, _cid, "s" <> token]} <- triples, do: token

    body =
      Jason.encode!([
        2,
        %{
          "t" => "m",
          "d" => [
            ["ainstance_id", bitstring(instance_id)],
            ["areceipts", %{"t" => "l", "d" => Enum.map(receipts, &bitstring/1)}]
          ]
        }
      ])

    {:ok, {{_, 200, _}, _, answer}} =
      :httpc.request(
        :post,
        {~c"#{base}/hologram/sse/handshake",
         [{~c"connection", ~c"close"}, {~c"cookie", ~c"#{cookie}"}], ~c"application/json", body},
        [],
        body_format: :binary
      )

    handshake_id = Jason.decode!(answer)["handshakeId"]
    query = URI.encode_query(handshake_id: handshake_id, instance_id: instance_id)

    {:ok, socket} =
      :gen_tcp.connect(
        String.to_charlist(host),
        port,
        [:binary, active: false, recbuf: 4096],
        5_000
      )

    :ok =
      :gen_tcp.send(
        socket,
        "GET /hologram/sse?#{query} HTTP/1.1\r\nhost: #{host}\r\ncookie: #{cookie}\r\n" <>
          "accept: text/event-stream\r\n\r\n"
      )

    {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(socket, 0, 5_000)
    socket
  end

  defp bitstring(string), do: "b0" <> Base.encode16(string, case: :lower)
end
