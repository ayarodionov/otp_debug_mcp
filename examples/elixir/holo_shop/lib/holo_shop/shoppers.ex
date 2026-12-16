defmodule HoloShop.Shoppers do
  @moduledoc """
  The sale's shoppers, simulated: 40 tabs on fast connections that read
  every update as it comes, and 8 on phones on a slow network, each
  reading 8 to 24 KB a second where the sale sends about 60, arriving
  over the first 20 seconds. A tab whose stream ends opens it again a
  second later, as Hologram's client does, once it has read what was
  already on its way.
  """
  alias HoloShop.Tab

  def start(base) do
    for _ <- 1..40, do: spawn(fn -> tab(base, :fast) end)

    for _ <- 1..8 do
      spawn(fn ->
        Process.sleep(:rand.uniform(20_000))
        tab(base, {:slow, 4096 * :rand.uniform(3)})
      end)
    end

    :ok
  end

  defp tab(base, pace) do
    try do
      socket = Tab.open(base)
      read(socket, pace)
    catch
      _, _ -> :ok
    end

    Process.sleep(1_000)
    tab(base, pace)
  end

  defp read(socket, :fast) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _} -> read(socket, :fast)
      {:error, _} -> :closed
    end
  end

  # Every half second, `bytes` of what's there.
  defp read(socket, {:slow, bytes}) do
    Process.sleep(500)

    case :gen_tcp.recv(socket, bytes, 30_000) do
      {:ok, _} -> read(socket, {:slow, bytes})
      {:error, _} -> :closed
    end
  end
end
