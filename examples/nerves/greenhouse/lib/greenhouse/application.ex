defmodule Greenhouse.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    start_distribution()

    children = [
      Greenhouse.Bus,
      Greenhouse.Uplink,
      Greenhouse.Uploader,
      Greenhouse.Climate,
      Greenhouse.Sensors
    ]

    result = Supervisor.start_link(children, strategy: :one_for_one, name: Greenhouse.Supervisor)
    # The only line on the console: RingLogger has everything else.
    IO.puts("greenhouse ready: #{node()}")
    result
  end

  # Nerves doesn't start distribution. This is docs/nerves.md's recipe:
  # loopback only, one fixed port, reached through an SSH tunnel.
  defp start_distribution do
    epmd =
      System.find_executable("epmd") ||
        Path.join([:code.root_dir(), "erts-#{:erlang.system_info(:version)}", "bin", "epmd"])

    {_, 0} = System.cmd(epmd, ["-daemon"])
    Application.put_env(:kernel, :inet_dist_listen_min, 9100)
    Application.put_env(:kernel, :inet_dist_listen_max, 9100)
    Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})
    {:ok, _} = Node.start(:"greenhouse@127.0.0.1")
    Node.set_cookie(:greenhousedemo)
  end
end
