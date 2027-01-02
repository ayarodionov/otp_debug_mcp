defmodule OtpDebugMcp.SourceCheck do
  @moduledoc """
  Whether a source checkout on this machine is the code the node runs, so
  that a cause is looked for, and a fix written, in the right version.

  The modules defined in the checkout's `.ex` and `.erl` files and loaded
  on the node are compared in two ways:

    * **compiled code**: the md5 of the code the node runs, and its line
      table's, against the `.beam` files of the checkout's own builds
      (`_build/*/lib/*/ebin`, `ebin`). An md5 covers a module's code, not
      its line numbers, which is why the line table is compared too.
    * **positions**: for a module that no up-to-date build here matches,
      the line each function is defined on, in the node's `.beam` and in
      the source. That needs no build, and a stripped release has it too,
      as stack traces need it. An edit that moves no function doesn't show.

  Files here are read and parsed, never compiled or run. On the node,
  it reads the modules' md5 and `.beam` files.
  """

  alias OtpDebugMcp.{Checks, ModuleCode}

  # Files read, and modules whose positions are compared, at most: each of
  # those fetches and disassembles the node's .beam.
  @max_files 5_000
  @max_positions 60
  @listed 15

  @skipped_dirs ~w(_build deps node_modules ebin priv)

  @definers [:def, :defp, :defmacro, :defmacrop, :defdelegate, :defguard, :defguardp]

  # Calls in a module's body that generate no functions.
  @plain_calls [:@, :alias, :import, :require, :defmodule, :=]

  # Names the node has no atom for aren't loaded there.
  @loaded ~S"""
  lists:foldl(
    fun(Name, Acc) ->
      case catch list_to_existing_atom(Name) of
        M when is_atom(M) ->
          case code:is_loaded(M) of
            false -> Acc;
            {file, _} ->
              Md5 = erlang:get_module_info(M, md5),
              Disk = case code:which(M) of
                F when is_list(F), F =/= [] ->
                  case {beam_lib:md5(F), beam_lib:chunks(F, ["Line"], [allow_missing_chunks])} of
                    {{ok, {M, Md5}}, {ok, {M, [{_, L}]}}} when is_binary(L) -> {same, erlang:md5(L)};
                    {{ok, {M, Md5}}, _} -> {same, none};
                    _ -> other
                  end;
                _ -> none
              end,
              App = case application:get_application(M) of
                {ok, A} ->
                  case application:get_key(A, vsn) of {ok, V} -> {A, V}; _ -> {A, undefined} end;
                _ -> undefined
              end,
              [{Name, Md5, Disk, App} | Acc]
          end;
        _ -> Acc
      end
    end, [], Names).
  """

  @doc """
  Compares the checkout at `path` (a directory, or one source file) with
  the node's code; with `module`, only that module.
  """
  def report(path, module \\ nil) do
    path = Path.expand(path)

    with {:ok, files} <- source_files(path),
         sources = sources(files),
         {:ok, sources} <- only(sources, module, path),
         {:ok, loaded} <- loaded(sources, module) do
      root = build_root(path)
      builds = builds(root, loaded)

      {done, todo} =
        loaded
        |> Enum.map(&by_build(&1, sources, builds))
        |> Enum.split_with(&(&1.result == :same))

      {compared, left} = Enum.split(todo, @max_positions)
      results = done ++ Enum.map(compared, &by_positions/1)

      {:ok, result(path, root, sources, results, length(left), builds != %{})}
    end
  end

  # -- The checkout ---------------------------------------------------------------

  defp source_files(path) do
    cond do
      File.regular?(path) and Path.extname(path) in [".ex", ".erl"] ->
        {:ok, [path]}

      File.dir?(path) ->
        case walk([path], []) do
          [] -> {:error, "no .ex or .erl files under #{path}"}
          files when length(files) > @max_files -> {:error, too_many(path)}
          files -> {:ok, files}
        end

      true ->
        {:error,
         "#{path} isn't a directory or an .ex or .erl file on the machine this server runs on"}
    end
  end

  defp too_many(path),
    do:
      "more than #{@max_files} source files under #{path}: give the directory of one application"

  # Stops soon after the limit; symlinks aren't followed, so there are no cycles.
  defp walk([], files), do: files
  defp walk(_, files) when length(files) > @max_files, do: files

  defp walk([dir | rest], files) do
    entries =
      case File.ls(dir) do
        {:ok, names} -> Enum.sort(names)
        _ -> []
      end

    {dirs, found} =
      Enum.reduce(entries, {[], []}, fn name, {dirs, found} ->
        full = Path.join(dir, name)

        case File.lstat(full) do
          {:ok, %{type: :directory}} ->
            if name in @skipped_dirs or String.starts_with?(name, "."),
              do: {dirs, found},
              else: {[full | dirs], found}

          {:ok, %{type: :regular}} ->
            if Path.extname(name) in [".ex", ".erl"],
              do: {dirs, [full | found]},
              else: {dirs, found}

          _ ->
            {dirs, found}
        end
      end)

    walk(dirs ++ rest, found ++ files)
  end

  # Module name, as the node's atom is written => where it's defined, and
  # the functions defined in it.
  defp sources(files) do
    files
    |> Task.async_stream(&definitions/1, timeout: :infinity)
    |> Enum.flat_map(fn {:ok, defs} -> defs end)
    |> Map.new(&{&1.module, &1})
  end

  @doc """
  The modules a source file defines, each with its functions' names and
  the lines they're defined on, from its syntax alone: macros aren't
  expanded, so functions they generate aren't there. `macro_calls` has the
  lines of the module's body where a macro that may generate functions is
  called, as `use` is. `dynamic` is true where the source defines
  functions whose names it doesn't spell out.
  """
  def definitions(file) do
    with {:ok, text} <- File.read(file),
         {:ok, modules} <- parse(Path.extname(file), text) do
      Enum.map(modules, &Map.put(&1, :file, file))
    else
      _ -> []
    end
  end

  defp parse(".ex", text) do
    with {:ok, ast} <- Code.string_to_quoted(text, emit_warnings: false),
         do: {:ok, modules(ast, nil)}
  end

  defp parse(".erl", text) do
    with {:ok, tokens, _} <- :erl_scan.string(String.to_charlist(text)) do
      forms = forms(tokens)

      case Enum.find_value(forms, &erlang_module/1) do
        nil ->
          :error

        module ->
          {:ok,
           [
             %{
               module: module,
               functions:
                 for([{:atom, line, name}, {:"(", _} | _] <- forms, do: {"#{name}", line})
                 |> group(),
               macro_calls: [],
               dynamic: Enum.any?(forms, &parse_transform?/1)
             }
           ]}
      end
    end
  end

  defp forms(tokens) do
    tokens
    |> Enum.chunk_while(
      [],
      fn
        {:dot, _}, form -> {:cont, Enum.reverse(form), []}
        token, form -> {:cont, [token | form]}
      end,
      fn _ -> {:cont, []} end
    )
  end

  defp erlang_module([{:-, _}, {:atom, _, :module}, {:"(", _}, {:atom, _, name} | _]),
    do: Atom.to_string(name)

  defp erlang_module(_), do: nil

  defp parse_transform?([{:-, _}, {:atom, _, :compile} | rest]),
    do: Enum.any?(rest, &match?({:atom, _, :parse_transform}, &1))

  defp parse_transform?(_), do: false

  defp modules({:defmodule, _, [name, [{:do, body} | _]]}, outer) do
    case module_name(name, outer) do
      nil ->
        []

      module ->
        {defs, dynamic} = functions(body)

        [
          %{
            module: module,
            functions: group(defs),
            macro_calls: macro_calls(body),
            dynamic: dynamic
          }
          | modules(body, module)
        ]
    end
  end

  defp modules({:quote, _, _}, _), do: []

  defp modules({a, _, args}, outer) when is_list(args),
    do: modules(a, outer) ++ modules(args, outer)

  defp modules({a, b}, outer), do: modules(a, outer) ++ modules(b, outer)
  defp modules(list, outer) when is_list(list), do: Enum.flat_map(list, &modules(&1, outer))
  defp modules(_, _), do: []

  defp module_name({:__aliases__, _, [:"Elixir" | _] = parts}, _), do: join(parts)

  defp module_name({:__aliases__, _, [first | _] = parts}, outer) when is_atom(first),
    do: join([outer || "Elixir" | parts])

  defp module_name(name, _) when is_atom(name), do: Atom.to_string(name)
  defp module_name(_, _), do: nil

  defp join(parts), do: Enum.map_join(parts, ".", &to_string/1)

  # The functions of a module's body, without those of modules inside it.
  defp functions({:quote, _, _}), do: {[], false}
  defp functions({:defmodule, _, _}), do: {[], false}

  defp functions({kind, meta, [head | _]}) when kind in @definers do
    case function_name(head) do
      nil -> {[], true}
      name -> {[{Atom.to_string(name), meta[:line]}], false}
    end
  end

  defp functions({a, _, args}) when is_list(args), do: functions([a | args])
  defp functions({a, b}), do: functions([a, b])

  defp functions(list) when is_list(list) do
    Enum.reduce(list, {[], false}, fn x, {defs, dynamic} ->
      {d, dyn} = functions(x)
      {d ++ defs, dyn or dynamic}
    end)
  end

  defp functions(_), do: {[], false}

  # Calls nested in others (in an `if`, or a macro's do block) count too:
  # their macros may generate functions as well.
  defp macro_calls({:__block__, _, statements}), do: Enum.flat_map(statements, &macro_calls/1)

  defp macro_calls({name, meta, args}) when is_list(args) do
    cond do
      name in @definers or name in @plain_calls -> []
      meta[:line] -> [meta[:line] | Enum.flat_map(blocks(args), &macro_calls/1)]
      true -> []
    end
  end

  defp macro_calls(_), do: []

  defp blocks(args) do
    case List.last(args) do
      [{:do, _} | _] = kw -> Keyword.values(kw)
      _ -> []
    end
  end

  defp function_name({:when, _, [head | _]}), do: function_name(head)
  defp function_name({:unquote, _, _}), do: nil
  defp function_name({name, _, _}) when is_atom(name), do: name
  defp function_name(_), do: nil

  defp group(defs), do: Enum.group_by(defs, &elem(&1, 0), &elem(&1, 1))

  defp only(sources, nil, _), do: {:ok, sources}

  defp only(sources, module, path) do
    name = String.trim(module, "'")

    case Enum.find([name, "Elixir." <> name], &is_map_key(sources, &1)) do
      nil ->
        {:error,
         "no .ex or .erl file under #{path} defines #{module} (a module a macro defines, or a defimpl, isn't found)"}

      found ->
        {:ok, Map.take(sources, [found])}
    end
  end

  # -- The node -------------------------------------------------------------------

  defp loaded(sources, module) do
    names = sources |> Map.keys() |> Enum.map(&String.to_charlist/1)

    case Checks.remote_eval(@loaded, Names: names) do
      {:ok, []} when module != nil ->
        {:error, "#{module} isn't loaded on the node"}

      {:ok, []} ->
        {:error,
         "none of the #{map_size(sources)} modules defined there is loaded on the node: it's another project's source, or the node hasn't loaded them yet"}

      {:ok, rows} ->
        {:ok,
         rows
         |> Enum.map(fn {name, md5, disk, app} ->
           %{module: to_string(name), md5: md5, disk: disk, app: app}
         end)
         |> Enum.sort_by(& &1.module)}

      err ->
        err
    end
  end

  # -- Compiled code --------------------------------------------------------------

  # The closest directory, from `path` up, that has a build.
  defp build_root(path) do
    dir = if File.dir?(path), do: path, else: Path.dirname(path)

    dir
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.reduce_while(nil, fn d, _ ->
      cond do
        File.dir?(Path.join(d, "_build")) -> {:halt, d}
        Path.dirname(d) == d -> {:halt, dir}
        true -> {:cont, nil}
      end
    end)
  end

  defp builds(root, loaded) do
    names = MapSet.new(loaded, & &1.module)

    for dir <- ["_build/*/lib/*/ebin", "ebin", "apps/*/ebin"],
        beam <- Path.wildcard(Path.join([root, dir, "*.beam"])),
        name = Path.basename(beam, ".beam"),
        name in names,
        {:ok, {_, md5}} <- [:beam_lib.md5(String.to_charlist(beam))],
        reduce: %{} do
      acc ->
        build = %{file: beam, md5: md5, lines: lines_md5(beam), mtime: mtime(beam)}
        Map.update(acc, name, [build], &[build | &1])
    end
  end

  defp lines_md5(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [~c"Line"], [:allow_missing_chunks]) do
      {:ok, {_, [{_, lines}]}} when is_binary(lines) -> :erlang.md5(lines)
      _ -> :none
    end
  end

  defp mtime(file) do
    case File.stat(file, time: :posix) do
      {:ok, %{mtime: t}} -> t
      _ -> 0
    end
  end

  defp by_build(m, sources, builds) do
    source = sources[m.module]
    here = Map.get(builds, m.module, [])
    same_code = Enum.filter(here, &(&1.md5 == m.md5))
    changed = mtime(source.file)
    fresh? = &(&1.mtime >= changed)

    same? =
      Enum.any?(same_code, fn b ->
        fresh?.(b) and match?({:same, _}, m.disk) and m.disk == {:same, b.lines}
      end)

    Map.merge(m, %{
      source: source,
      result: if(same?, do: :same),
      same_code: same_code != [],
      same_fresh: Enum.any?(same_code, fresh?),
      fresh_build: Enum.any?(here, fresh?)
    })
  end

  # -- Positions ------------------------------------------------------------------

  # Loaded, but not from the file on the node's code path, which is the
  # one that could be read.
  defp by_positions(%{disk: disk} = m) when disk in [:other, :none] do
    cond do
      m.same_fresh ->
        %{m | result: :same}

      m.fresh_build ->
        Map.merge(m, %{result: :unsure, why: in_memory() <> ", and it isn't the build here"})

      true ->
        Map.merge(m, %{
          result: :unsure,
          why: in_memory() <> ", and no up-to-date build here matches it"
        })
    end
  end

  defp by_positions(m) do
    case ModuleCode.fetch(m.module) do
      {:ok, info} ->
        {at, differences} = compare(info, m.source)

        cond do
          differences != [] ->
            Map.merge(m, %{result: :differs, differences: differences})

          at == 0 and not m.same_fresh ->
            %{m | result: :no_functions}

          m.same_fresh ->
            %{m | result: :same}

          m.fresh_build ->
            Map.merge(m, %{
              result: :unsure,
              why:
                "every function is on the same line, but the compiled code isn't the build's here: an edit that moved no function, or another compiler version, configuration or MIX_ENV"
            })

          true ->
            %{m | result: :same_lines}
        end

      {:error, reason} ->
        Map.merge(m, %{result: :unsure, why: "couldn't read its .beam: #{text(reason)}"})
    end
  end

  defp in_memory,
    do:
      "the code running isn't from the .beam on the node's code path (hot-loaded, or compiled in memory)"

  defp text(reason) when is_binary(reason), do: reason
  defp text(reason), do: inspect(reason)

  @doc """
  Compares where a module's functions are defined: `info` from
  `OtpDebugMcp.ModuleCode`, `source` from `definitions/1`. Returns how many
  could be compared, and those that aren't on the same line.
  """
  def compare(info, source) do
    rows =
      for f <- info.functions,
          {file, line} <- [written(ModuleCode.origin(info, f))],
          own?(file, source.file),
          {name, _} = ModuleCode.source_name(f),
          not String.starts_with?(name, ["-", "__"]),
          not String.contains?(name, " (overridable "),
          line not in source.macro_calls do
        {ModuleCode.label(f), line, source.functions[name]}
      end

    Enum.reduce(rows, {0, []}, fn
      {label, line, nil}, {n, diffs} ->
        if missing_counts?(info, source),
          do: {n + 1, [%{function: label, node_line: line, here: "not defined"} | diffs]},
          else: {n, diffs}

      {label, line, lines}, {n, diffs} ->
        if line in lines,
          do: {n + 1, diffs},
          else:
            {n + 1,
             [
               %{
                 function: label,
                 node_line: line,
                 here: "line #{Enum.min_by(lines, &abs(&1 - line))}"
               }
               | diffs
             ]}
    end)
    |> then(fn {n, diffs} -> {n, Enum.sort_by(diffs, & &1.node_line)} end)
  end

  # A function the source doesn't spell out may be a macro's: only
  # Elixir's debug info tells those apart.
  defp missing_counts?(info, source) do
    not source.dynamic and
      (Path.extname(source.file) == ".erl" or info.debug_info == :elixir)
  end

  defp written(%{generated_by: _}), do: nil

  defp written(origin) do
    with at when is_binary(at) <- origin[:written_at] || origin[:defined_at],
         [_, file, line] <- Regex.run(~r/^(.*):(\d+)$/s, at) do
      {file, String.to_integer(line)}
    else
      _ -> nil
    end
  end

  defp own?("the module's own file", _), do: true
  defp own?(file, source), do: Path.basename(file) == Path.basename(source)

  # -- The answer -----------------------------------------------------------------

  defp result(path, root, sources, results, left, builds?) do
    by = Enum.group_by(results, & &1.result)
    count = fn k -> length(by[k] || []) end

    differing = by[:differs] || []
    unsure = by[:unsure] || []

    status =
      cond do
        differing != [] -> :differs
        unsure != [] or left > 0 -> :unsure
        by[:same_lines] == nil and by[:same] == nil -> :unsure
        by[:same_lines] -> :same_lines
        true -> :same
      end

    git = git(path, results)

    %{
      status: status,
      conclusion: conclusion(status, length(results), differing, unsure, left, builds?, git),
      checkout:
        %{path: path}
        |> put(:build, builds? && Path.join(root, "_build"))
        |> put(:git, git),
      node_applications:
        for(%{app: {app, vsn}} <- results, uniq: true, do: "#{app} #{vsn}") |> Enum.sort(),
      modules:
        %{
          in_checkout: map_size(sources),
          on_node: length(results) + left,
          same: count.(:same),
          same_lines: count.(:same_lines),
          differ: count.(:differs),
          unsure: count.(:unsure)
        }
        |> put(:no_functions, count.(:no_functions) > 0 && count.(:no_functions))
        |> put(:not_compared, left > 0 && left),
      interpretation: interpretation()
    }
    |> put(
      :differing,
      differing != [] && differing |> Enum.take(@listed) |> Enum.map(&differing/1)
    )
    |> put(
      :unsure,
      unsure != [] &&
        unsure |> Enum.take(@listed) |> Enum.map(&%{module: label(&1.module), why: &1.why})
    )
  end

  defp differing(m) do
    %{
      module: label(m.module),
      file: m.source.file,
      code:
        if(m.same_code,
          do: "the same as a build here: only its lines moved",
          else: "not that of any build here"
        ),
      functions: Enum.take(m.differences, 5),
      functions_differing: length(m.differences)
    }
  end

  defp conclusion(:same, n, _, _, _, _, _),
    do:
      "This checkout is the code the node runs: the #{n} modules compared match, compiled code and line numbers."

  defp conclusion(:same_lines, n, _, _, _, builds?, _),
    do:
      "Probably the code the node runs: in the #{n} modules compared, every function is on the same line. An edit that moved no function wouldn't show: #{if builds?, do: "the build here is older than the source for some of them, so compile it", else: "there's no build here; compile it"} and check again to be sure."

  defp conclusion(:unsure, n, _, [], 0, _, _),
    do:
      "Couldn't tell: the #{n} modules compared define no functions of their own, and no up-to-date build here matches. Compile the checkout and check again, or give a larger part of it."

  defp conclusion(:unsure, n, _, unsure, left, _, _),
    do:
      "No difference found, but not everything could be told: #{length(unsure)} of #{n} modules are unsure#{if left > 0, do: ", and #{left} more weren't compared (give one module, or a smaller directory)"}."

  defp conclusion(:differs, n, [first | _] = differing, _, _, _, git) do
    if Enum.all?(differing, & &1.same_code) do
      [d | _] = first.differences

      "The same code as a build here, but this source's line numbers aren't the node's: in #{length(differing)} of #{n} modules, as #{label(first.module)}'s #{d.function}, on line #{d.node_line} on the node and #{d.here} here. Something that isn't code (comments, docs, blank lines) was added or removed, or the source was edited after that build. Use module_code's at for a stack trace's lines."
    else
      not_the_code(n, Enum.reject(differing, & &1.same_code), git)
    end
  end

  defp not_the_code(n, [first | _] = differing, git) do
    [d | _] = first.differences

    "This checkout is NOT the code the node runs: #{length(differing)} of #{n} modules differ. In #{label(first.module)}, #{d.function} is on line #{d.node_line} on the node and #{d.here} here. Line numbers in this node's stack traces point to the wrong code in these files. Find the version deployed (node_applications has the versions)#{if git[:modified], do: ", or set aside the uncommitted changes", else: ""} before reading the cause or writing a fix here; module_code shows the code that runs."
  end

  # What's checked out, if git tracks it: a dependency under deps/ is in
  # the project's repository, but the project's commit isn't its own. The repository's own settings can't have git run
  # anything for these: fsmonitor is off.
  defp git(path, results) do
    dir = if File.dir?(path), do: path, else: Path.dirname(path)

    with {:ok, tracked} when tracked != "" <- run_git(dir, ["ls-files", "--", "."]),
         {:ok, commit} <- run_git(dir, ["describe", "--always", "--tags", "--abbrev=10"]) do
      files = results |> Enum.map(& &1.source.file) |> Enum.uniq()

      modified =
        case run_git(dir, ["status", "--porcelain", "--no-renames", "-z", "--", "."]) do
          {:ok, out} ->
            changed = for <<_::binary-size(3), f::binary>> <- String.split(out, <<0>>), do: f

            Enum.filter(files, fn file ->
              Enum.any?(changed, &String.ends_with?(file, "/" <> &1))
            end)

          _ ->
            []
        end

      %{commit: String.trim(commit)}
      |> put(:modified, modified != [] && Enum.take(modified, @listed))
    else
      _ -> nil
    end
  end

  defp run_git(dir, args) do
    case System.cmd("git", ["-C", dir, "-c", "core.fsmonitor=false" | args],
           stderr_to_stdout: true,
           env: [{"GIT_OPTIONAL_LOCKS", "0"}]
         ) do
      {out, 0} -> {:ok, out}
      _ -> :error
    end
  rescue
    ErlangError -> :error
  end

  defp label("Elixir." <> name), do: name
  defp label(name), do: name

  defp put(map, _key, value) when value in [nil, false], do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp interpretation do
    """
    status: same (compiled code and line numbers are those of an
    up-to-date build here), same_lines (every function is on the same
    line, but no up-to-date build here to compare the code with), differs
    (functions are on other lines, or not defined here), unsure (see
    each module's why). modules.no_functions: modules such as structs and
    schemas, without functions whose lines could be compared, and no
    up-to-date build here. Compared: modules defined in the checkout and
    loaded on the node; not protocols, defimpls, or modules macros
    define. checkout.git.modified: compared files with uncommitted
    changes. differing: node_line is where the running code has the
    function, here where this source has it. Nothing was compiled.
    """
  end
end
