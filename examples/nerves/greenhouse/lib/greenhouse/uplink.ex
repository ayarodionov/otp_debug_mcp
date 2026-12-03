defmodule Greenhouse.Uplink do
  @moduledoc """
  Stands in for the cellular modem and the broker behind it: it
  acknowledges each message, 400 ms after it arrives.
  """
  require Logger

  @port 8883
  @latency_ms 400

  def port, do: @port

  def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  def start_link do
    {:ok, listen} =
      :gen_tcp.listen(@port, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    pid = spawn_link(fn -> accept(listen) end)
    :ok = :gen_tcp.controlling_process(listen, pid)
    Logger.info("uplink: connected over the cellular modem")
    {:ok, pid}
  end

  defp accept(listen) do
    {:ok, socket} = :gen_tcp.accept(listen)
    server = spawn(fn -> receive(do: (:go -> serve(socket))) end)
    :ok = :gen_tcp.controlling_process(socket, server)
    send(server, :go)
    accept(listen)
  end

  defp serve(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _message} ->
        Process.sleep(@latency_ms)
        :ok = :gen_tcp.send(socket, "ack\n")
        serve(socket)

      {:error, _} ->
        :ok
    end
  end
end
