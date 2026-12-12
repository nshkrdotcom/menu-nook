defmodule NookDesktop.JarvisHost.Scanner do
  @moduledoc "Read-only Git status for a deliberately enrolled local checkout."
  alias NookDesktop.JarvisHost.Process, as: Runner
  alias NookDesktop.JarvisHost.Trace
  @max_output 262_144
  @args ~w(--no-optional-locks -c core.fsmonitor=false -c core.untrackedCache=false -c status.submoduleSummary=false)
  @status ~w(status --porcelain=v2 -z --branch --untracked-files=normal --ignore-submodules=all --no-renames --no-ahead-behind)
  defp env do
    # Discard inherited Git environment overrides, tracing and executable paths.
    reset =
      for {k, _} <- System.get_env(),
          String.starts_with?(String.upcase(k), "GIT_"),
          do: {String.to_charlist(k), false}

    overrides = [
      {~c"GIT_TERMINAL_PROMPT", ~c"0"},
      {~c"GIT_OPTIONAL_LOCKS", ~c"0"},
      {~c"GIT_NO_LAZY_FETCH", ~c"1"},
      {~c"GIT_ALLOW_PROTOCOL", ~c""},
      {~c"GIT_CONFIG_COUNT", ~c"0"},
      {~c"GIT_CONFIG_NOSYSTEM", ~c"1"},
      {~c"GIT_CONFIG_GLOBAL",
       if(match?({:win32, _}, :os.type()), do: ~c"NUL", else: ~c"/dev/null")}
    ]

    Map.to_list(Map.merge(Map.new(reset), Map.new(overrides)))
  end

  def scan(project, _operation, registry) do
    with {:ok, path, config} <- GenServer.call(registry, {:lookup, project}, 2_000),
         {:ok, path} <- validate_root(path, config),
         {:ok, raw} <- status(path, config),
         {:ok, facts} <- parse(raw) do
      {:ok, facts}
    else
      _ -> {:error, :scan_unavailable}
    end
  rescue
    _ -> {:error, :scan_unavailable}
  catch
    :exit, _ -> {:error, :scan_unavailable}
  end

  # Discovery is from fixed Git status, not model-generated locators.
  def work_changes(project, registry, identity \\ false) do
    with {:ok, path, config} <-
           work_step(:lookup, GenServer.call(registry, {:lookup, project}, 2_000)),
         {:ok, path} <- work_step(:checkout, validate_root(path, config)),
         {:ok, raw} <- status(path, config, :status),
         {:ok, facts} <- work_step(:status_parse, parse(raw)),
         {:ok, discovery} <- status(path, config, :work_status),
         {:ok, _discovery_facts, paths} <- work_step(:work_status_parse, work_paths(discovery)) do
      if identity,
        do: {:ok, path, config, facts, paths, observed_oid(discovery)},
        else: {:ok, path, config, facts, paths}
    else
      {:error, _} = error -> error
    end
  rescue
    error -> {:error, {:work_discovery, :exception, error.__struct__}}
  catch
    :exit, _ -> {:error, {:work_discovery, :registry_unavailable}}
  end

  defp observed_oid(raw) do
    case parse_head(raw) do
      {:ok, oid} -> oid
      _ -> nil
    end
  end

  defp work_step(stage, {:error, reason}) do
    Trace.emit(:git_command, %{component: :scanner, stage: stage, status: :error, reason: reason})
    {:error, {:work_discovery, stage, reason}}
  end

  defp work_step(_, result), do: result

  def work_diff(path, config, relative) do
    with true <- NookDesktop.JarvisHost.Work.safe_project_path?(relative),
         {:ok, raw} <- work_step(:diff_config, run_git(path, config, :config)),
         true <- safe_config?(raw),
         {:ok, diff} <- work_step(:diff, run_git(path, config, {:work_diff, relative})) do
      {:ok, diff}
    else
      false -> {:error, :diff_policy_denied}
      {:error, _} = error -> error
    end
  end

  # Exact first-parent membership without materializing a potentially huge
  # rev-list. Both operations use the immutable observed frontier, not HEAD.
  def first_parent_distance(path, config, frontier, ancestor) do
    with true <- revision?(frontier) and revision?(ancestor),
         :ok <- history_scope(path, config),
         {:ok, raw} <- run_git(path, config, {:history_distance, frontier, ancestor}),
         {distance, ""} <- Integer.parse(String.trim(raw)),
         true <- distance in 0..999_999_999,
         {:ok, actual} <- ancestor_at(path, config, frontier, distance),
         true <- actual == ancestor do
      {:ok, distance}
    else
      false -> {:error, :history_not_current_first_parent}
      {:error, _} = error -> error
      _ -> {:error, :invalid_history}
    end
  end

  def ancestor_at(path, config, frontier, distance)
      when is_integer(distance) and distance in 0..999_999_999 do
    with true <- revision?(frontier),
         :ok <- history_scope(path, config),
         {:ok, raw} <-
           run_git(path, config, {:history_ancestor, frontier, Integer.to_string(distance)}),
         oid = String.trim(raw),
         true <- revision?(oid) do
      {:ok, oid}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_history}
    end
  end

  def parent_at(path, config, revision) do
    with true <- revision?(revision),
         :ok <- history_scope(path, config),
         {:ok, raw} <- run_git(path, config, {:history_one, revision}),
         {:ok, [{^revision, parent}]} <- parse_history(raw, nil, revision) do
      {:ok, parent}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_history}
    end
  end

  def split_diff(path, config, relative) do
    with true <- NookDesktop.JarvisHost.Work.safe_project_path?(relative),
         :ok <- history_scope(path, config),
         {:ok, staged} <- run_git(path, config, {:index_diff, relative}),
         {:ok, unstaged} <- run_git(path, config, {:unstaged_diff, relative}) do
      {:ok, {staged, unstaged}}
    else
      {:error, _} = error -> error
      _ -> {:error, :diff_policy_denied}
    end
  end

  def revision?(value),
    do: is_binary(value) and Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, value)

  # The initial observation covers the twelve newest first-parent commits.
  # Subsequent pages start at the last durably admitted commit, in order.
  # A discontinuity is reported, never silently treated as a fast-forward.
  def history(project, previous, registry, expected_head \\ nil) do
    with true <- is_nil(previous) or revision?(previous),
         {:ok, path, config} <-
           history_step(:lookup, GenServer.call(registry, {:lookup, project}, 2_000)),
         {:ok, path} <- history_step(:checkout, validate_root(path, config)),
         :ok <- history_step(:policy, history_scope(path, config)),
         {:ok, raw} <- history_step(:status, status(path, config)),
         {:ok, facts} <- history_step(:status_parse, parse(raw)),
         {:ok, head} <- history_step(:head, parse_head(raw)),
         :ok <- observed_head(previous, head),
         :ok <- expected_history_head(head, expected_head),
         {:ok, revisions} <-
           history_step(:revision_list, run_git(path, config, {:history, previous})),
         {:ok, chain} <-
           history_step(
             :chain,
             parse_history(revisions, previous, head, not is_nil(expected_head))
           ),
         :ok <- history_step(:tip, history_tip(chain, previous, head)) do
      {:ok, path, config, facts, chain}
    else
      false -> {:error, :invalid_revision}
      {:error, _} = error -> error
    end
  end

  # Retained repair is tied to the already observed durable frontier. A
  # moved HEAD is not proof that a retained revision is outside the chain.
  defp expected_history_head(_, nil), do: :ok
  defp expected_history_head(head, head), do: :ok

  defp expected_history_head(head, expected) do
    Trace.emit(:history_tip, %{
      component: :scanner,
      stage: :tip,
      status: :error,
      head: head,
      frontier: expected,
      check: :head_mismatch
    })

    {:error, :checkout_frontier_changed}
  end

  defp observed_head(previous, head) do
    Trace.emit(:history_tip, %{
      component: :scanner,
      stage: :observed_head,
      frontier: previous,
      head: head,
      status: :ok
    })

    :ok
  end

  @doc false
  def history_step(stage, {:error, reason}) do
    Trace.emit(:history_chain, %{
      component: :scanner,
      stage: stage,
      status: :error,
      reason: reason
    })

    {:error, {:history_stage, stage, reason}}
  end

  def history_step(_, result), do: result

  def parse_head(raw) when is_binary(raw) do
    case for(<<"# branch.oid ", oid::binary>> <- :binary.split(raw, <<0>>, [:global]), do: oid) do
      [oid] -> if revision?(oid), do: {:ok, oid}, else: {:error, :head_unavailable}
      _ -> {:error, :head_unavailable}
    end
  end

  def history_tip(chain, previous, head) do
    tip =
      case List.last(chain) do
        {commit, _} -> commit
        nil -> previous
      end

    valid = tip == head

    Trace.emit(:history_tip, %{
      component: :scanner,
      frontier: previous,
      head: head,
      last_commit: tip,
      status: if(valid, do: :ok, else: :error),
      check: if(valid, do: :head_matches, else: :head_mismatch),
      chain_count: length(chain)
    })

    if valid, do: :ok, else: {:error, :history_discontinuity_or_changed}
  end

  def parse_history(raw, previous, head \\ nil, classify_off_chain \\ false)
      when is_binary(raw) do
    rows =
      parse_chain(raw)

    if is_list(rows) and Enum.all?(rows, &valid_row?/1) do
      chain = Enum.map(rows, fn [commit | parents] -> {commit, List.first(parents)} end)
      chain = if is_nil(previous), do: Enum.reverse(chain), else: chain

      {first_commit, first_parent, last_commit} = chain_bounds(chain, previous)

      broken =
        Enum.find(Enum.chunk_every(chain, 2, 1, :discard), fn [{commit, _}, {_, parent}] ->
          commit != parent
        end)

      check =
        validate_chain(previous, first_parent, broken, chain)

      Trace.emit(:history_chain, %{
        component: :scanner,
        stage: :chain,
        frontier: previous,
        head: head,
        first_commit: first_commit,
        first_parent: first_parent,
        last_commit: last_commit,
        check: check,
        status: if(check == :ok, do: :ok, else: :error),
        chain_count: length(chain),
        bytes: byte_size(raw)
      })

      if broken do
        [{expected, _}, {commit, actual}] = broken

        Trace.emit(:history_chain, %{
          component: :scanner,
          stage: :link,
          status: :error,
          frontier: expected,
          commit: commit,
          parent: actual,
          check: :noncontiguous_chain
        })
      end

      history_result(check, chain, classify_off_chain, head, broken, last_commit)
    else
      Trace.emit(:history_chain, %{
        component: :scanner,
        stage: :chain,
        frontier: previous,
        head: head,
        status: :error,
        check: :malformed_revision_rows,
        bytes: byte_size(raw)
      })

      {:error, :invalid_history}
    end
  end

  def commit_paths(path, config, revision) do
    with true <- revision?(revision),
         :ok <- history_scope(path, config),
         {:ok, raw} <- run_git(path, config, {:commit_paths, revision}),
         true <- raw == "" or :binary.last(raw) == 0 do
      {:ok, raw |> :binary.split(<<0>>, [:global]) |> Enum.reject(&(&1 == "")) |> Enum.uniq()}
    else
      false -> {:error, :invalid_commit_paths}
      {:error, _} = error -> error
    end
  end

  def commit_diff(path, config, revision, relative) do
    with true <- revision?(revision) and NookDesktop.JarvisHost.Work.safe_project_path?(relative),
         :ok <- history_scope(path, config) do
      run_git(path, config, {:commit_diff, revision, relative})
    else
      false -> {:error, :history_resource_denied}
      {:error, _} = error -> error
    end
  end

  # No object alternates, grafts, worktree redirection or remote object fetch.
  defp history_scope(path, config) do
    metadata = [
      "objects/info/alternates",
      "objects/info/http-alternates",
      "info/grafts",
      "commondir"
    ]

    with true <-
           policy_check(
             :no_redirected_metadata,
             Enum.all?(
               metadata,
               &(File.lstat(Path.join([path, ".git", &1])) == {:error, :enoent})
             )
           ),
         {:ok, raw} <- run_git(path, config, :config),
         true <- policy_check(:safe_config, safe_config?(raw)),
         true <-
           policy_check(
             :ordinary_git_directories,
             Enum.all?(["objects", "objects/pack", "refs"], fn rel ->
               match?({:ok, %{type: :directory}}, File.lstat(Path.join([path, ".git", rel])))
             end)
           ),
         true <-
           policy_check(
             :no_partial_clone,
             not Enum.any?(:binary.split(raw, <<0>>, [:global]), fn record ->
               key = record |> :binary.split("\n") |> hd() |> String.downcase()
               String.ends_with?(key, ".promisor") or key == "extensions.partialclone"
             end)
           ) do
      :ok
    else
      _ -> {:error, :history_policy_denied}
    end
  end

  defp policy_check(check, valid) do
    unless valid,
      do: Trace.emit(:history_policy, %{component: :scanner, check: check, status: :denied})

    valid
  end

  def work_paths(raw) do
    with {:ok, facts} <- parse(raw) do
      paths =
        raw
        |> :binary.split(<<0>>, [:global])
        |> Enum.flat_map(fn record ->
          work_path(record)
        end)
        |> Enum.uniq()
        |> Enum.sort()

      {:ok, facts, paths}
    end
  end

  def validate(path, config) do
    with {:ok, canonical} <- validate_root(path, config),
         {:ok, raw} <- status(canonical, config),
         {:ok, _} <- parse(raw),
         do: {:ok, canonical}
  end

  defp validate_root(path, config) when is_binary(path) and byte_size(path) <= 2048 do
    with true <- Path.type(path) == :absolute and not String.starts_with?(path, ["//", "\\\\"]),
         true <- not String.contains?(path, [<<0>>, "\r", "\n", "\""]),
         canonical = Path.expand(path),
         true <- File.dir?(Path.join(canonical, ".git")),
         true <- match?({:ok, %{type: :regular}}, File.lstat(Path.join(canonical, ".git/config"))),
         :ok <- local_root(canonical, config) do
      {:ok, canonical}
    else
      _ -> {:error, :invalid_checkout}
    end
  end

  defp validate_root(_, _), do: {:error, :invalid_checkout}

  defp local_root(path, config) do
    case :os.type() do
      {:win32, _} ->
        if Runner.run(config.helper, ["--jarvis-checkout", path]) == {:ok, "OK"},
          do: :ok,
          else: :error

      _ ->
        # Reject symlink components rather than silently follow them.
        [root | parts] = Path.split(path) ++ [".git"]

        {_, valid} =
          Enum.reduce(
            parts,
            {root, match?({:ok, %{type: :directory}}, File.lstat(root))},
            fn part, {base, valid} ->
              next = Path.join(base, part)
              {next, valid and match?({:ok, %{type: :directory}}, File.lstat(next))}
            end
          )

        if valid, do: :ok, else: :error
    end
  end

  defp status(path, config, kind \\ :status) do
    # Git status can invoke configured clean filters. Refuse filter definitions
    # and config includes instead of trusting repository-provided executables.
    with {:ok, raw} <- work_step(:config, run_git(path, config, :config)),
         true <- safe_config?(raw),
         {:ok, result} <- work_step(kind, run_git(path, config, kind)) do
      {:ok, result}
    else
      false -> {:error, {:work_discovery, :config, :unsafe_config}}
      {:error, _} = error -> error
    end
  end

  def safe_config?(raw) when is_binary(raw) and byte_size(raw) <= @max_output do
    raw == "" or
      (:binary.last(raw) == 0 and
         Enum.all?(:binary.split(raw, <<0>>, [:global]), fn record ->
           key = record |> :binary.split("\n") |> hd()

           String.valid?(key) and
             not String.starts_with?(String.downcase(key), ["filter.", "include.", "includeif."]) and
             String.downcase(key) not in ["core.worktree", "extensions.worktreeconfig"]
         end))
  end

  def safe_config?(_), do: false

  defp run_git(path, config, kind) do
    started = System.monotonic_time(:millisecond)
    raw = run_git_result(path, config, kind)
    windows? = match?({:win32, _}, :os.type())
    result = if windows?, do: native_scan_result(raw), else: unix_scan_result(raw)
    operation = if is_tuple(kind), do: elem(kind, 0), else: kind

    fields = %{
      component: :scanner,
      operation: operation,
      duration_ms: System.monotonic_time(:millisecond) - started,
      bytes:
        case(raw) do
          {:ok, bytes} -> byte_size(bytes)
          _ -> nil
        end,
      exit_code:
        case(raw) do
          {:error, {:exit_status, code}} -> code
          {:ok, _} -> 0
          _ -> nil
        end,
      commit: if(operation in [:commit_paths, :commit_diff], do: elem(kind, 1))
    }

    Trace.emit(:git_command, Map.merge(Trace.outcome(result), fields))
    result
  end

  defp unix_scan_result({:error, {:exit_status, _}}), do: {:error, :process_failed}
  defp unix_scan_result(result), do: result

  defp run_git_result(path, %{git: git, helper: helper}, kind) do
    case :os.type() do
      {:win32, _} ->
        {flag, extra} =
          native_command(kind)

        Runner.run(helper, [flag, git || "", path] ++ extra,
          env: env(),
          timeout: if(kind == :config, do: 3_000, else: 12_000),
          report_exit: true
        )

      _ ->
        tail =
          git_arguments(kind)

        Runner.run(
          git,
          @args ++
            [
              "--no-replace-objects",
              "--literal-pathspecs",
              "--no-pager",
              "-C",
              path,
              "--git-dir=" <> Path.join(path, ".git"),
              "--work-tree=" <> path
            ] ++ tail,
          env: env(),
          timeout: if(kind == :config, do: 2_000, else: 10_000),
          report_exit: true
        )
    end
  end

  @native_failures %{
    10 => :invalid_native_root,
    11 => :invalid_native_target,
    12 => :command_limit,
    13 => :pipe_setup,
    14 => :child_start,
    15 => :child_job,
    16 => :child_timeout,
    17 => :pipe_read,
    18 => :output_limit,
    19 => :child_failed,
    20 => :output_write
  }
  defp native_scan_result({:error, {:exit_status, code}}),
    do: {:error, Map.get(@native_failures, code, :native_helper_failed)}

  defp native_scan_result(result), do: result

  defp valid_facts?(facts),
    do: Enum.all?(~w(staged modified untracked conflicted), &(facts[&1] in 0..1_000_000))

  @doc "Parse fixed Git porcelain-v2 NUL-delimited records; discard all names and upstream details."
  def parse(binary) when is_binary(binary) and byte_size(binary) in 1..@max_output do
    if :binary.last(binary) != 0, do: {:error, :invalid_git_status}, else: parse_records(binary)
  end

  def parse(_), do: {:error, :invalid_git_status}

  defp parse_records(binary) do
    records = :binary.split(binary, <<0>>, [:global])

    initial = %{
      "branch" => nil,
      "staged" => 0,
      "modified" => 0,
      "untracked" => 0,
      "conflicted" => 0
    }

    result =
      Enum.reduce_while(records, {:ok, initial, false}, fn record, {:ok, acc, head?} ->
        case record do
          <<"# branch.head ", branch::binary>> when not head? ->
            parse_branch(branch, acc)

          <<"# branch.head ", _::binary>> ->
            {:halt, {:error, :invalid_git_status}}

          <<"# ", _::binary>> ->
            {:cont, {:ok, acc, head?}}

          <<"1 ", x, y, " ", _::binary>> ->
            count_changes(x, acc, y, head?)

          <<"u ", _::binary>> ->
            {:cont, {:ok, Map.update!(acc, "conflicted", &(&1 + 1)), head?}}

          <<"? ", _::binary>> ->
            {:cont, {:ok, Map.update!(acc, "untracked", &(&1 + 1)), head?}}

          "" ->
            {:cont, {:ok, acc, head?}}

          _ ->
            {:halt, {:error, :invalid_git_status}}
        end
      end)

    finish_status(result)
  end

  defp history_result(check, chain, classify_off_chain, head, broken, last_commit) do
    cond do
      check == :ok ->
        {:ok, chain}

      # Classify only a complete, internally consistent range ending at
      # the expected HEAD. A malformed or moving chain remains a failure.
      off_chain?(classify_off_chain, check, head) and chain != [] and is_nil(broken) and
        length(Enum.uniq_by(chain, &elem(&1, 0))) == length(chain) and last_commit == head ->
        {:error, :history_not_current_first_parent}

      true ->
        {:error, :history_discontinuity}
    end
  end

  defp parse_work_path(record) do
    case String.split(record, " ", parts: 2) do
      ["?", path] ->
        [{path, :untracked}]

      _ ->
        case String.split(record, " ", parts: 11) do
          ["u", _, _, _, _, _, mode, _, _, _, path]
          when mode in ["100644", "100755"] ->
            [{path, :tracked}]

          ["u", _, _, _, _, _, "000000", _, _, _, path] ->
            [{path, :deleted}]

          _ ->
            []
        end
    end
  end

  defp git_arguments(:config) do
    ~w(config --local --null --list --no-includes)
  end

  defp git_arguments(:status) do
    @status
  end

  defp git_arguments(:work_status) do
    Enum.map(
      @status,
      &if(&1 == "--untracked-files=normal", do: "--untracked-files=all", else: &1)
    )
  end

  defp git_arguments({:work_diff, relative}) do
    ~w(diff --no-ext-diff --no-textconv --no-color --no-renames --no-relative --ignore-submodules=all --unified=3 HEAD --) ++
      [relative]
  end

  defp git_arguments({:history, nil}) do
    ~w(rev-list --first-parent --parents --max-count=12 HEAD --)
  end

  defp git_arguments({:history_one, revision}) do
    ~w(rev-list --first-parent --parents --max-count=1) ++ [revision, "--"]
  end

  defp git_arguments({:history_distance, frontier, ancestor}) do
    ~w(rev-list --first-parent --count) ++ [ancestor <> ".." <> frontier, "--"]
  end

  defp git_arguments({:history_ancestor, frontier, distance}) do
    ~w(rev-parse --verify) ++ [frontier <> "~" <> distance <> "^{commit}"]
  end

  defp git_arguments({:index_diff, relative}) do
    ~w(diff --no-ext-diff --no-textconv --no-color --no-renames --no-relative --ignore-submodules=all --unified=3 --cached HEAD --) ++
      [relative]
  end

  defp git_arguments({:unstaged_diff, relative}) do
    ~w(diff --no-ext-diff --no-textconv --no-color --no-renames --no-relative --ignore-submodules=all --unified=3 --) ++
      [relative]
  end

  defp git_arguments({:history, previous}) do
    ~w(rev-list --first-parent --parents --reverse) ++ [previous <> "..HEAD", "--"]
  end

  defp git_arguments({:commit_paths, revision}) do
    ~w(diff-tree --root --no-commit-id -r --name-only --no-renames --diff-merges=first-parent -z) ++
      [revision, "--"]
  end

  defp git_arguments({:commit_diff, revision, relative}) do
    ~w(show --format= --no-ext-diff --no-textconv --no-color --no-renames --no-relative --ignore-submodules=all --diff-merges=first-parent --unified=3) ++
      [revision, "--", relative]
  end

  defp count_changes(x, acc, y, head?) do
    acc = if x != ?., do: Map.update!(acc, "staged", &(&1 + 1)), else: acc
    acc = if y != ?., do: Map.update!(acc, "modified", &(&1 + 1)), else: acc
    {:cont, {:ok, acc, head?}}
  end

  defp validate_chain(previous, first_parent, broken, chain) do
    cond do
      not is_nil(previous) and first_parent != previous -> :frontier_not_first_parent
      not is_nil(broken) -> :noncontiguous_chain
      length(Enum.uniq_by(chain, &elem(&1, 0))) != length(chain) -> :duplicate_commit
      true -> :ok
    end
  end

  defp work_path(record) do
    if String.valid?(record) do
      case String.split(record, " ", parts: 9) do
        ["1", _, _, _, _, mode, _, _, path] when mode in ["100644", "100755"] ->
          [{path, :tracked}]

        ["1", _, _, _, _, "000000", _, _, path] ->
          [{path, :deleted}]

        _ ->
          parse_work_path(record)
      end
    else
      []
    end
  end

  defp native_command(:config) do
    {"--jarvis-config", []}
  end

  defp native_command(:status) do
    {"--jarvis-scan", []}
  end

  defp native_command(:work_status) do
    {"--jarvis-work-status", []}
  end

  defp native_command({:work_diff, relative}) do
    {"--jarvis-work-diff", [relative]}
  end

  defp native_command({:history, previous}) do
    {"--jarvis-history", [previous || "-"]}
  end

  defp native_command({:history_one, revision}) do
    {"--jarvis-history-one", [revision]}
  end

  defp native_command({:history_distance, frontier, ancestor}) do
    {"--jarvis-history-distance", [frontier, ancestor]}
  end

  defp native_command({:history_ancestor, frontier, distance}) do
    {"--jarvis-history-ancestor", [frontier, distance]}
  end

  defp native_command({:index_diff, relative}) do
    {"--jarvis-index-diff", [relative]}
  end

  defp native_command({:unstaged_diff, relative}) do
    {"--jarvis-unstaged-diff", [relative]}
  end

  defp native_command({:commit_paths, revision}) do
    {"--jarvis-commit-paths", [revision]}
  end

  defp native_command({:commit_diff, revision, relative}) do
    {"--jarvis-commit-diff", [revision, relative]}
  end

  defp parse_branch(branch, acc) do
    if String.valid?(branch) and byte_size(branch) in 1..256 do
      {:cont,
       {:ok, Map.put(acc, "branch", if(branch == "(detached)", do: nil, else: branch)), true}}
    else
      {:halt, {:error, :invalid_branch}}
    end
  end

  defp off_chain?(classify_off_chain, check, head) do
    classify_off_chain and check == :frontier_not_first_parent and
      is_binary(head)
  end

  defp parse_chain(raw) do
    if String.valid?(raw) and (raw == "" or String.ends_with?(raw, "\n")) do
      raw
      |> String.split("\n", trim: true)
      |> Enum.map(fn line -> String.split(String.trim(line), " ", trim: true) end)
    else
      :invalid
    end
  end

  defp finish_status(result) do
    case result do
      {:ok, facts, true} ->
        if valid_facts?(facts), do: {:ok, facts}, else: {:error, :invalid_facts}

      _ ->
        {:error, :invalid_git_status}
    end
  end

  defp valid_row?(row) do
    row != [] and Enum.all?(row, &revision?/1)
  end

  defp chain_bounds([], previous), do: {nil, previous, previous}

  defp chain_bounds([{first, parent} | _] = chain, _) do
    {first, parent, elem(List.last(chain), 0)}
  end
end
