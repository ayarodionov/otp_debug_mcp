defmodule Greenhouse.Uploader do
  @moduledoc """
  Sends each reading to the cloud over the uplink, and waits for its
  acknowledgement before the next.
  """
  use GenServer
  require Logger

  @ack_timeout_ms 5_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", Greenhouse.Uplink.port(), [
        :binary,
        packet: :line,
        active: false
      ])

    {:ok, %{socket: socket, sent: 0}}
  end

  @impl true
  def handle_info({:reading, kind, value, at}, %{socket: socket} = state) do
    :ok = :gen_tcp.send(socket, "#{kind} #{value} #{at}\n")

    case :gen_tcp.recv(socket, 0, @ack_timeout_ms) do
      {:ok, "ack\n"} ->
        {:noreply, %{state | sent: state.sent + 1}}

      {:error, reason} ->
        Logger.warning("uplink: no ack for a #{kind} reading: #{inspect(reason)}")
        {:noreply, state}
    end
  end
end
