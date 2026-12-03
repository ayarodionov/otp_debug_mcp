defmodule Greenhouse.Bus do
  @moduledoc """
  The I2C bus, i2c-1, with what is wired to it. Simulated: a TMP102
  temperature sensor at 0x48 answers; the HDC1080 humidity sensor at 0x40
  doesn't (its cable is loose). Like the HAL it stands in for, `read/2`
  returns the bytes it got, and a device that doesn't answer gives none.
  """
  use GenServer
  require Logger

  @expected %{0x48 => "TMP102 temperature", 0x40 => "HDC1080 humidity"}
  @present [0x48]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def read(address, bytes), do: GenServer.call(__MODULE__, {:read, address, bytes})

  @impl true
  def init(nil) do
    # The scan at boot, logged once.
    for {address, part} <- Enum.sort(@expected) do
      if address in @present do
        Logger.info("i2c-1: #{part} sensor at #{hex(address)}")
      else
        Logger.error(
          "i2c-1: no answer from the #{part} sensor at #{hex(address)} (nak): " <>
            "check its cable. Its readings will be empty."
        )
      end
    end

    {:ok, %{}}
  end

  @impl true
  def handle_call({:read, address, bytes}, _from, state) do
    data =
      if address in @present,
        # 25.0-25.9 °C, in the TMP102's 12-bit format.
        do: <<400 + :rand.uniform(15)::12, 0::4>> |> binary_part(0, bytes),
        else: <<>>

    {:reply, {:ok, data}, state}
  end

  defp hex(address), do: "0x" <> Integer.to_string(address, 16)
end
