defmodule OtpDebugMcp.DockerLauncherTest do
  @moduledoc """
  `otp-debug-docker`'s choices, against a made-up `docker`. What it reads
  inside a container is tested with a real one, by the Image workflow.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../rel/overlays/bin/otp-debug-docker", __DIR__)

  # Nodes as the probe prints them: name, port, proto, cookie's source, cookie.
  defp docker(containers) do
    dir =
      Path.join(System.tmp_dir!(), "odd_#{System.pid()}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for {name, nodes} <- containers,
        do:
          File.write!(
            Path.join(dir, name <> ".nodes"),
            Enum.map(nodes, &(Enum.join(&1, "\t") <> "\n"))
          )

    File.write!(Path.join(dir, "docker"), ~S"""
    #!/bin/sh
    d=$(dirname "$0")
    case "$1" in
      version) ;;
      ps)
        for f in "$d"/*.nodes; do n=$(basename "$f" .nodes); echo "$n|"; done
        echo "debugger|https://github.com/ayarodionov/otp_debug_mcp"
        echo "web|" ;;
      top)
        if [ "$2" = web ]; then echo "1 nginx"; else echo "1 beam.smp -- -bindir /b -progname erl --"; fi ;;
      inspect) [ -f "$d/$4.nodes" ] && echo true ;;
      exec) cat "$d/$4.nodes" ;;
      run) echo "RUN $*"; echo "NODE=$OTP_DEBUG_MCP_NODE COOKIE=$OTP_DEBUG_MCP_COOKIE FLAGS=$ERL_FLAGS" ;;
    esac
    """)

    File.chmod!(Path.join(dir, "docker"), 0o755)
    dir
  end

  defp launch(dir, args \\ [], env \\ %{}) do
    clean =
      for v <- ~w(OTP_DEBUG_DOCKER_CONTAINER OTP_DEBUG_DOCKER_NODE OTP_DEBUG_DOCKER_IMAGE
                  OTP_DEBUG_MCP_COOKIE OTP_DEBUG_MCP_NODE ERL_FLAGS),
          into: %{},
          do: {v, nil}

    env = clean |> Map.merge(%{"PATH" => dir <> ":/usr/bin:/bin"}) |> Map.merge(env)
    System.cmd("/bin/sh", [@script | args], env: Map.to_list(env), stderr_to_stdout: true)
  end

  @shop ["shop@abc", "-", "-", "its command line", "s3cret"]

  test "the only node: its name and cookie, in the environment, on its network" do
    assert {out, 0} = launch(docker(%{"app" => [@shop]}))
    assert out =~ "--network container:app "
    assert out =~ "NODE=shop@abc COOKIE=s3cret FLAGS=\n"
    [run] = Regex.run(~r/^RUN .*$/m, out)
    refute run =~ "s3cret"
  end

  test "several: it says which, unless told; the cookies aren't printed" do
    dir =
      docker(%{"app" => [@shop], "pay" => [["pay@def", "-", "-", "its command line", "other"]]})

    assert {out, 1} = launch(dir)
    assert out =~ "more than one node"
    assert out =~ "app: shop@abc" and out =~ "pay: pay@def"
    refute out =~ "s3cret" or out =~ "other"

    assert {listed, 0} = launch(dir, ["--list"])
    refute listed =~ "s3cret" or listed =~ "RUN"

    assert {picked, 0} = launch(dir, [], %{"OTP_DEBUG_DOCKER_CONTAINER" => "pay"})
    assert picked =~ "NODE=pay@def COOKIE=other"
    assert {by_node, 0} = launch(dir, [], %{"OTP_DEBUG_DOCKER_NODE" => "shop@abc"})
    assert by_node =~ "container:app "
  end

  test "what wasn't found can be given" do
    dir = docker(%{"app" => [["-", "-", "-", "-", ""]]})
    assert {out, 1} = launch(dir)
    assert out =~ "no node name found"

    assert {out, 1} = launch(dir, [], %{"OTP_DEBUG_DOCKER_NODE" => "late@abc"})
    assert out =~ "no cookie found for late@abc"

    given = %{"OTP_DEBUG_DOCKER_NODE" => "late@abc", "OTP_DEBUG_MCP_COOKIE" => "mine"}
    assert {out, 0} = launch(dir, [], given)
    assert out =~ "NODE=late@abc COOKIE=mine"
  end

  test "a node without epmd is dialed on its port; TLS is refused" do
    assert {out, 0} = launch(docker(%{"app" => [List.replace_at(@shop, 1, "9300")]}))
    assert out =~ "FLAGS= -erl_epmd_port 9300"
    assert {out, 1} = launch(docker(%{"app" => [List.replace_at(@shop, 2, "inet_tls")]}))
    assert out =~ "TLS distribution"
  end

  test "no Erlang VM, no such container, an unknown argument" do
    assert {out, 1} =
             launch(docker(%{"app" => [@shop]}), [], %{"OTP_DEBUG_DOCKER_CONTAINER" => "x"})

    assert out =~ "there is no container x"
    assert {out, 2} = launch(docker(%{"app" => [@shop]}), ["--wat"])
    assert out =~ "unknown argument"
  end
end
