defmodule OtpDebugMcp.SourceCheckTest do
  use ExUnit.Case, async: false

  import OtpDebugMcp.ToolCase

  alias OtpDebugMcp.{TestTarget, Tools}

  @shop """
  defmodule OtpdbgSrc.Shop do
    use GenServer
    defguard is_sku(x) when is_binary(x)
    defdelegate size(list), to: Kernel, as: :length

    @doc "Starts it."
    def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:price, sku}, _from, state) when is_sku(sku) do
      {:reply, price(sku), state}
    end

    defp price(sku), do: byte_size(sku) * 100

    defmodule Cart do
      def new, do: []
    end

    defmodule Item do
      defstruct [:sku]
    end
  end
  """

  @stock """
  -module(otpdbg_src_stock).
  -export([count/1, add/2]).
  -define(STEP, 1).

  count(S) -> maps:size(S).

  add(Sku, S) ->
      maps:update_with(Sku, fun(N) -> N + ?STEP end, ?STEP, S).
  """

  # The node runs a stripped build, as `mix release` makes; `checkout`
  # starts with the source and the build it came from.
  setup do
    base = Path.join(System.tmp_dir!(), "otpdbg_src_#{System.unique_integer([:positive])}")
    release = Path.join(base, "release")
    checkout = Path.join(base, "checkout")
    ebin = Path.join(checkout, "_build/dev/lib/shop/ebin")
    for d <- [release, ebin, "#{checkout}/lib", "#{checkout}/src"], do: File.mkdir_p!(d)
    ex = Path.join(checkout, "lib/shop.ex")
    erl = Path.join(checkout, "src/otpdbg_src_stock.erl")
    File.write!(ex, @shop)
    File.write!(erl, @stock)
    build(ex, erl, ebin)

    for beam <- Path.wildcard("#{ebin}/*.beam") do
      copy = Path.join(release, Path.basename(beam))
      File.cp!(beam, copy)
      {:ok, _} = :beam_lib.strip(String.to_charlist(copy))
    end

    target = TestTarget.start()

    on_exit(fn ->
      TestTarget.stop(target)
      File.rm_rf!(base)
    end)

    true = TestTarget.call(target, :code, :add_patha, [~c"#{release}"])
    load(target)
    {:ok, _} = TestTarget.connect(target)
    %{target: target, checkout: checkout, ebin: ebin, ex: ex, erl: erl, release: release}
  end

  defp load(target) do
    for m <- [OtpdbgSrc.Shop, OtpdbgSrc.Shop.Cart, OtpdbgSrc.Shop.Item, :otpdbg_src_stock] do
      {:module, ^m} = TestTarget.call(target, :code, :ensure_loaded, [m])
    end
  end

  # In a VM of its own, so the test node doesn't load these modules.
  defp build(ex, erl, ebin) do
    {_, 0} = System.cmd("elixirc", ["-o", ebin, ex], stderr_to_stdout: true)
    {:ok, _} = :compile.file(String.to_charlist(erl), [:debug_info, outdir: ~c"#{ebin}"])
  end

  defp check(params), do: call_tool_json(Tools.SourceCheck, params)

  defp edit(file, from, to),
    do: File.write!(file, String.replace(File.read!(file), from, to, global: false))

  # Later than any build, whatever the file system's clock resolution.
  defp newer(file), do: File.touch!(file, System.os_time(:second) + 60)

  test "the checkout the node's release was built from", %{checkout: dir} do
    assert {:ok, r} = check(%{path: dir})
    assert r["status"] == "same"
    assert %{"in_checkout" => 4, "on_node" => 4, "same" => 4} = r["modules"]
    assert r["conclusion"] =~ "is the code the node runs"
  end

  test "without a build, by the functions' lines", %{checkout: dir} do
    File.rm_rf!("#{dir}/_build")
    assert {:ok, r} = check(%{path: dir})
    assert r["status"] == "same_lines"
    assert %{"same_lines" => 3, "differ" => 0, "no_functions" => 1} = r["modules"]
    assert r["conclusion"] =~ "An edit that moved no function wouldn't show"
  end

  test "functions that moved, in Elixir and Erlang", %{checkout: dir, ex: ex, erl: erl} do
    File.rm_rf!("#{dir}/_build")
    edit(ex, "  defp price(", "  def sale(sku), do: div(price(sku), 2)\n\n  defp price(")
    edit(erl, "add(Sku", "empty() -> #{"\#{}"}.\n\nadd(Sku")

    assert {:ok, r} = check(%{path: dir})
    assert r["status"] == "differs"
    assert r["conclusion"] =~ "NOT the code the node runs"
    by = Map.new(r["differing"], &{&1["module"], &1})

    assert [%{"function" => "price/1", "node_line" => 17, "here" => "line 19"}] =
             by["OtpdbgSrc.Shop"]["functions"]

    assert [%{"function" => "add/2", "node_line" => 7, "here" => "line 9"}] =
             by["otpdbg_src_stock"]["functions"]
  end

  test "an edit that moves no function shows against its build", %{
    checkout: dir,
    ex: ex,
    erl: erl,
    ebin: ebin
  } do
    edit(ex, "* 100", "* 120")
    build(ex, erl, ebin)
    assert {:ok, r} = check(%{path: dir})
    assert r["status"] == "unsure"
    assert [%{"module" => "OtpdbgSrc.Shop", "why" => why}] = r["unsure"]
    assert why =~ "compiled code isn't the build's here"
    assert r["modules"]["same"] == 3
  end

  test "only lines moved: the code is the same, its line numbers aren't", %{
    checkout: dir,
    ex: ex,
    erl: erl,
    ebin: ebin
  } do
    edit(ex, "  @doc", "  # A comment.\n  @doc")
    build(ex, erl, ebin)
    assert {:ok, r} = check(%{path: dir, module: "OtpdbgSrc.Shop"})
    assert r["status"] == "differs"
    assert r["conclusion"] =~ "The same code as a build here"
    assert [%{"code" => "the same as a build here" <> _}] = r["differing"]
  end

  test "a source edited after its build isn't taken for the build", %{checkout: dir, ex: ex} do
    edit(ex, "* 100", "* 120")
    newer(ex)
    assert {:ok, r} = check(%{path: ex})
    assert r["status"] == "same_lines"
    assert r["conclusion"] =~ "older than the source"
    assert {:ok, %{"modules" => %{"same" => 1}}} = check(%{path: dir, module: "otpdbg_src_stock"})
  end

  test "code hot-loaded over the release's", %{target: target, checkout: dir} do
    forms = [
      {:attribute, 1, :module, :otpdbg_src_stock},
      {:attribute, 1, :export, [count: 1]},
      {:function, 1, :count, 1, [{:clause, 1, [{:var, 1, :_}], [], [{:integer, 1, 0}]}]}
    ]

    {:ok, mod, bin} = :compile.forms(forms)
    {:module, _} = TestTarget.call(target, :code, :load_binary, [mod, ~c"hot", bin])
    assert {:ok, r} = check(%{path: dir})
    assert r["status"] == "unsure"
    assert [%{"module" => "otpdbg_src_stock", "why" => why}] = r["unsure"]
    assert why =~ "hot-loaded"
  end

  test "git: the commit, and the compared files with changes", %{checkout: dir, ex: ex} do
    git = fn args ->
      {_, 0} =
        System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
          cd: dir,
          stderr_to_stdout: true
        )
    end

    git.(["init", "-q"])
    git.(["add", "lib", "src"])
    git.(["commit", "-q", "--no-gpg-sign", "-m", "one"])
    git.(["tag", "v1.2.3"])
    assert {:ok, r} = check(%{path: dir})
    assert r["checkout"]["git"] == %{"commit" => "v1.2.3"}

    # Inside the repository, but not in it: the commit isn't its version.
    File.mkdir_p!("#{dir}/deps/shop")
    File.cp!(ex, "#{dir}/deps/shop/shop.ex")
    assert {:ok, r} = check(%{path: "#{dir}/deps/shop"})
    refute r["checkout"]["git"]

    edit(ex, "  @doc", "\n\n  @doc")
    newer(ex)
    assert {:ok, r} = check(%{path: dir})
    assert r["status"] == "differs"
    assert r["checkout"]["git"]["modified"] == [ex]
  end

  test "errors that say what to do", %{checkout: dir} do
    assert {:error, text} = call_tool(Tools.SourceCheck, %{path: dir, module: "Nope.Missing"})
    assert text =~ "defines Nope.Missing"
    assert {:error, text} = call_tool(Tools.SourceCheck, %{path: "#{dir}/nope"})
    assert text =~ "on the machine this server runs on"

    other = Path.join(dir, "lib/other.ex")
    File.write!(other, "defmodule OtpdbgSrc.NotOnTheNode do\nend\n")
    assert {:error, text} = call_tool(Tools.SourceCheck, %{path: other})
    assert text =~ "another project's source"
  end
end
