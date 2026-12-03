defmodule Greenhouse.Humidity do
  @moduledoc "The HDC1080 driver: reads relative humidity every 3 s and passes it on."
  use GenServer

  @address 0x40
  @every_ms 3_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    Process.send_after(self(), :poll, @every_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:poll, state) do
    {:ok, raw} = Greenhouse.Bus.read(@address, 2)
    send(Greenhouse.Uploader, {:reading, :humidity, convert(raw), System.os_time(:millisecond)})
    Process.send_after(self(), :poll, @every_ms)
    {:noreply, state}
  end

  # Relative humidity, from the HDC1080's 16-bit register (datasheet 8.6.2).
  defp convert(<<value::16>>), do: Float.round(value * 100 / 65_536, 1)
end
