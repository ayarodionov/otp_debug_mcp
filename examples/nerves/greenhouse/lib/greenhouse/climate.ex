defmodule Greenhouse.Climate do
  @moduledoc "Reads the temperature 20 times a second and passes each reading on."
  use GenServer

  @every_ms 50

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :timer.send_interval(@every_ms, :poll)
    {:ok, nil}
  end

  @impl true
  def handle_info(:poll, state) do
    {:ok, <<raw::12, _::4>>} = Greenhouse.Bus.read(0x48, 2)
    send(Greenhouse.Uploader, {:reading, :temperature, raw / 16, System.os_time(:millisecond)})
    {:noreply, state}
  end
end
