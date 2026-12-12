defmodule NookDesktop.JarvisHost.Work do
  @moduledoc """
  Explicit checkout change observation through the bounded native helper and
  scanner. The model never chooses a resource or invokes a command. A pin and
  ordinary activity do not establish document focus, authorship or intent.
  """
  alias NookDesktop.JarvisHost, as: H
  alias H.Trace

  @apps ~w(code notepad devenv)
  @extensions ~w(.ex .exs .c .h .md .txt .py .js .ts)
  @max_bytes 2_048
  @interval_ms 10_000
  @max_acquired_bytes 262_144
  @project_excerpt_bytes 4_096
  @batch_size 4
  @commit_page_size 4

  def interval_ms, do: @interval_ms
  def valid_grant?(nil), do: true

  def valid_grant?(
        %{
          "project_id" => project,
          "application" => app,
          "resource" => path,
          "retain" => true,
          "local_inference" => true
        } = grant
      ) do
    map_size(grant) == 5 and H.Wire.id?(project) and app in @apps and safe_relative?(path)
  end

  def valid_grant?(_), do: false

  def safe_relative?(path) when is_binary(path) and byte_size(path) in 1..128 do
    String.valid?(path) and Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.\/-]*\z/, path) and
      String.downcase(Path.extname(path)) in @extensions and
      Enum.all?(String.split(path, "/"), fn part ->
        part != "" and not String.starts_with?(part, ".") and not String.ends_with?(part, ".") and
          not Regex.match?(~r/\A(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|\z)/i, part) and
          not Regex.match?(
            ~r/(credential|secret|password|token|private|\.env|keyring|id_rsa|id_ed25519|config)/i,
            part
          )
      end)
  end

  def safe_relative?(_), do: false

  # Defense in depth. An explicit non-sensitive file grant is still necessary;
  # pattern checks cannot prove that source contains no private material.
  def safe_text?(text) when is_binary(text) and byte_size(text) in 1..@max_bytes do
    String.valid?(text) and not Regex.match?(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, text) and
      not Regex.match?(
        ~r/(-----BEGIN[^\r\n]*PRIVATE KEY|password|passwd|credential|api[_-]?key|access[_-]?token|secret|authorization|bearer\s|github_pat_|gh[pousr]_|sk-[A-Za-z0-9])/i,
        text
      )
  end

  def safe_text?(_), do: false

  def sample(grant, text, scan) do
    if not is_nil(grant) and valid_grant?(grant) and safe_text?(text) do
      resource = grant["resource"]

      {:ok,
       %{
         "application" => grant["application"],
         "resource_id" => hash(grant["project_id"] <> ":" <> String.downcase(resource)),
         "label" => resource,
         "revision" => hash(text),
         "text" => text,
         "scan" => scan
       }}
    else
      {:error, :resource_withheld}
    end
  end

  # This is a scheduled observation under the exact grant, not a model-initiated
  # capability. Its evidence is admitted only after another native poll proves
  # the binding is still authorized. Scan and read are separate observations.
  def acquire(grant, registry) do
    Process.flag(:sensitive, true)

    with true <- not is_nil(grant) and valid_grant?(grant),
         project = grant["project_id"],
         {:ok, root, %{helper: helper} = config} <-
           GenServer.call(registry, {:lookup, project}, 2_000),
         true <- is_binary(helper),
         {:ok, before} <- read(helper, root, grant["resource"]),
         true <- safe_text?(before),
         {:ok, facts} <- H.Scanner.scan(project, nil, registry),
         {:ok, after_scan} <- read(helper, root, grant["resource"]),
         true <- before == after_scan,
         {:ok, ^root, ^config} <- GenServer.call(registry, {:lookup, project}, 2_000) do
      sample(grant, after_scan, facts)
    else
      _ -> {:error, :resource_or_scan_unavailable}
    end
  rescue
    _ -> {:error, :resource_or_scan_unavailable}
  catch
    :exit, _ -> {:error, :resource_or_scan_unavailable}
  end

  def project_grant(project),
    do: %{
      "project_id" => project,
      "scope" => "changed_checkout",
      "retain" => true,
      "local_inference" => true
    }

  def project_grant?(
        %{
          "project_id" => project,
          "scope" => "changed_checkout",
          "retain" => true,
          "local_inference" => true
        } = grant
      ),
      do: map_size(grant) == 4 and H.Wire.id?(project)

  def project_grant?(_), do: false

  # Git supplies paths, never the model. Reject hidden, credential-like,
  # device and traversal components; no fixed application or extension list.
  def safe_project_path?(path) when is_binary(path) and byte_size(path) in 1..128 do
    String.valid?(path) and Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.\/ -]*\z/, path) and
      Enum.all?(String.split(path, "/"), fn part ->
        part != "" and not String.starts_with?(part, [".", " "]) and
          not String.ends_with?(part, [".", " "]) and
          not Regex.match?(~r/\A(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|\z)/i, part) and
          not Regex.match?(
            ~r/(credential|secret|password|token|private|\.env|keyring|id_rsa|id_ed25519|config|\.pem\z|\.pfx\z|\.key\z)/i,
            part
          )
      end)
  end

  def safe_project_path?(_), do: false

  # Full acquisition is checked before taking bounded excerpts. Pattern checks
  # are not a guarantee of nonsensitivity; the explicit project grant is key.
  defp safe_acquired?(raw) when is_binary(raw) and byte_size(raw) in 1..@max_acquired_bytes do
    String.valid?(raw) and not Regex.match?(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, raw) and
      not Regex.match?(
        ~r/(-----BEGIN[^\r\n]*PRIVATE KEY|(?:password|passwd|credential|api[_-]?key|access[_-]?token|secret)\s*[:=]\s*["']?[^\s"']+|authorization:\s*bearer\s|github_pat_|gh[pousr]_[A-Za-z0-9]+|\bsk-[A-Za-z0-9]{12,})/i,
        raw
      )
  end

  defp safe_acquired?(_), do: false

  # Rotate across all safe candidates rather than repeatedly favoring the
  # first modified file. Batch size is a scheduling budget, not grant scope.
  def select_paths(paths, cursor) do
    paths = paths |> Enum.filter(fn {path, _} -> safe_project_path?(path) end) |> Enum.sort()

    {before, after_cursor} =
      Enum.split_while(paths, fn {path, _} -> not is_nil(cursor) and path <= cursor end)

    selected = Enum.take(after_cursor ++ before, @batch_size)

    {selected,
     case List.last(selected) do
       {path, _} -> path
       nil -> nil
     end}
  end

  # Excerpts are UTF-8 safe and state whether the original was complete. Keep
  # both ends of longer acquisitions, with the full original digest separate.
  def resource_id(project, relative), do: hash(project <> ":" <> String.downcase(relative))

  def project_sample(project, relative, representation, raw, facts) do
    if H.Wire.id?(project) and safe_project_path?(relative) and safe_acquired?(raw) and
         representation in ~w(git_diff file_excerpt git_status) do
      complete = byte_size(raw) <= @project_excerpt_bytes
      text = if complete, do: raw, else: excerpt(raw)

      {:ok,
       %{
         "application" => nil,
         "resource_id" => resource_id(project, relative),
         "label" => relative,
         "revision" => hash(text),
         "text" => text,
         "scan" => facts,
         "representation" => representation,
         "complete" => complete,
         "content_sha256" => hash(raw)
       }}
    else
      {:error, :resource_withheld}
    end
  end

  defp excerpt(raw) do
    marker = "\n[intermediate content omitted]\n"
    budget = div(@project_excerpt_bytes - byte_size(marker), 2)
    prefix = raw |> binary_part(0, budget) |> trim_utf8_end()
    suffix = raw |> binary_part(byte_size(raw) - budget, budget) |> trim_utf8_start()
    prefix <> marker <> suffix
  end

  defp trim_utf8_end(text) do
    if String.valid?(text),
      do: text,
      else: trim_utf8_end(binary_part(text, 0, byte_size(text) - 1))
  end

  defp trim_utf8_start(text) do
    if String.valid?(text),
      do: text,
      else: trim_utf8_start(binary_part(text, 1, byte_size(text) - 1))
  end

  def acquire_project(grant, registry, cursor) do
    Process.flag(:sensitive, true)

    with true <- project_grant?(grant),
         project = grant["project_id"],
         :ok <- permitted(registry, project),
         {:ok, root, config, facts, paths, head} <-
           H.Scanner.work_changes(project, registry, true),
         true <- is_binary(Map.get(config, :helper)),
         {selected, next_cursor} = select_paths(paths, cursor),
         results =
           read_selected_paths(selected, project, registry, root, config, facts),
         :ok <- permitted(registry, project),
         :ok <- unchanged_scope(registry, project, root, config) do
      samples = for {:ok, sample} <- results, do: sample
      errors = for {:error, reason} <- results, do: reason

      status =
        selection_status(samples, errors, paths)

      active = for {path, _} <- paths, safe_project_path?(path), do: resource_id(project, path)

      Trace.emit(:history_page, %{
        component: :work,
        stage: :working_selection,
        project: project,
        paths: length(paths),
        examined: length(selected),
        included: length(samples),
        withheld: length(selected) - length(samples),
        excluded: length(paths) - length(active),
        remaining: max(0, length(active) - length(selected))
      })

      # A second status confirms the identity and membership after reads.
      # Individual diff samples remain observations, not an atomic tree.
      case H.Scanner.work_changes(project, registry, true) do
        {:ok, ^root, ^config, ^facts, ^paths, ^head} ->
          manifest = %{
            project_id: project,
            head: head,
            resources: active |> Enum.uniq() |> Enum.sort() |> Enum.take(2048),
            complete:
              length(active) == length(paths) and length(active) <= 2048 and
                (active != [] or
                   Enum.all?(~w(staged modified untracked conflicted), &(facts[&1] == 0)))
          }

          {:ok, samples, next_cursor, status, facts, manifest}

        _ ->
          {:error, :working_snapshot_changed}
      end
    else
      false -> {:error, :invalid_grant_or_helper}
      {:error, _} = error -> error
    end
  rescue
    error ->
      Trace.exception(:worker_exception, error, __STACKTRACE__, %{
        component: :work,
        stage: :working_acquisition
      })

      {:error, {:work_acquisition_exception, error.__struct__}}
  catch
    :exit, _ -> {:error, :work_registry_unavailable}
  end

  defp permitted(registry, project) do
    case GenServer.call(registry, {:checkout_permission, project}, 2_000) do
      :allowed -> :ok
      _ -> {:error, :work_permission_denied}
    end
  end

  # The native budget is a page size, not a permanent path limit. Once a
  # page is admitted, its immutable commit and next offset come from Jarvis.
  def acquire_history(project, previous, registry, progress \\ nil, recovery_bases \\ []) do
    Process.flag(:sensitive, true)

    with :ok <- permitted(registry, project),
         {:ok, root, config, facts, chain, remaining} <-
           history_target(project, previous, registry, progress, recovery_bases) do
      read_history_page(chain, project, registry, root, config, facts, progress, remaining)
    end
  rescue
    error ->
      Trace.exception(:worker_exception, error, __STACKTRACE__, %{
        component: :work,
        stage: :history_acquisition
      })

      {:error, :history_acquisition_failed}
  catch
    :exit, _ -> {:error, :history_registry_unavailable}
  end

  @doc "Repair a retained historical page under the same checkout authority."
  def acquire_backfill(project, frontier, registry, %{
        "commit" => commit,
        "parent" => parent,
        "paths" => count,
        "next" => offset
      }) do
    Process.flag(:sensitive, true)

    with :ok <- permitted(registry, project),
         {:ok, root, config, facts} <- retained_history_scope(project, frontier, registry, commit),
         {:ok, ^parent} <- H.Scanner.parent_at(root, config, commit),
         {:ok, paths} <-
           H.Scanner.history_step(:commit_paths, H.Scanner.commit_paths(root, config, commit)),
         true <-
           (length(paths) == count and offset >= 0 and offset < count) ||
             {:error, :history_page_changed},
         :ok <- permitted(registry, project),
         {:ok, sample} <-
           H.Scanner.history_step(
             :commit_patch,
             commit_sample(
               project,
               root,
               config,
               {commit, parent},
               paths,
               facts,
               registry,
               offset
             )
           ),
         :ok <- permitted(registry, project),
         :ok <- unchanged_scope(registry, project, root, config) do
      coverage = sample["coverage"]

      Trace.emit(:history_page, %{
        component: :work,
        stage: :backfill,
        project: project,
        commit: commit,
        parent: parent,
        frontier: frontier,
        offset: offset,
        paths: count,
        examined: coverage["examined"],
        included: coverage["included"],
        withheld: coverage["withheld"],
        remaining: coverage["remaining"],
        status: :acquired
      })

      {:ok, sample}
    end
  rescue
    error ->
      Trace.exception(:worker_exception, error, __STACKTRACE__, %{
        component: :work,
        stage: :backfill
      })

      {:error, :history_acquisition_failed}
  catch
    :exit, _ -> {:error, :history_registry_unavailable}
  end

  @doc "Acquire one page of an older, never-retained first-parent revision."
  def acquire_older(project, frontier, registry, %{
        "state" => "pending",
        "child" => child,
        "next" => commit,
        "offset" => offset,
        "paths" => count
      }) do
    Process.flag(:sensitive, true)

    with :ok <- permitted(registry, project),
         {:ok, root, config, facts, []} <-
           H.Scanner.history(project, frontier, registry, frontier),
         {:ok, _distance} <- H.Scanner.first_parent_distance(root, config, frontier, child),
         {:ok, ^commit} <- H.Scanner.parent_at(root, config, child),
         {:ok, parent} <- H.Scanner.parent_at(root, config, commit),
         {:ok, paths} <- H.Scanner.commit_paths(root, config, commit),
         true <- (is_nil(count) or count == length(paths)) and offset <= length(paths),
         :ok <- permitted(registry, project),
         {:ok, sample} <-
           commit_sample(project, root, config, {commit, parent}, paths, facts, registry, offset),
         :ok <- permitted(registry, project),
         :ok <- unchanged_scope(registry, project, root, config) do
      {:ok, sample}
    else
      {:error, _} = error -> error
      _ -> {:error, :older_history_changed}
    end
  rescue
    error ->
      Trace.exception(:worker_exception, error, __STACKTRACE__, %{
        component: :work,
        stage: :older_history
      })

      {:error, :history_acquisition_failed}
  catch
    :exit, _ -> {:error, :history_registry_unavailable}
  end

  defp retained_history_scope(project, frontier, registry, commit) do
    case H.Scanner.history(project, commit, registry, frontier) do
      {:ok, root, config, facts, _} ->
        {:ok, root, config, facts}

      {:error, {:history_stage, :revision_list, :output_limit}} ->
        with {:ok, root, config, facts, []} <-
               H.Scanner.history(project, frontier, registry, frontier),
             {:ok, _} <-
               H.Scanner.history_step(
                 :chain,
                 H.Scanner.first_parent_distance(root, config, frontier, commit)
               ),
             do: {:ok, root, config, facts}

      error ->
        error
    end
  end

  defp history_target(project, previous, registry, nil, recovery_bases) do
    case H.Scanner.history(project, previous, registry) do
      {:ok, root, config, facts, chain} ->
        {:ok, root, config, facts, chain, 0}

      {:error, {:history_stage, :revision_list, :output_limit}} = error
      when is_binary(previous) ->
        bounded_history_target(project, previous, registry, recovery_bases, error)

      {:error, {:history_stage, stage, reason}} = error
      when is_binary(previous) and
             ((stage == :chain and reason == :history_discontinuity) or
                (stage == :tip and reason == :history_discontinuity_or_changed)) ->
        reconcile_history(project, previous, registry, recovery_bases, error)

      result ->
        result
    end
  end

  # A previously admitted historical object is immutable. Finish its pages
  # even if HEAD has moved; subsequent discovery still checks ancestry.
  defp history_target(
         project,
         _previous,
         registry,
         %{"commit" => commit, "parent" => parent},
         _recovery_bases
       ) do
    with {:ok, root, config, facts, _paths} <- H.Scanner.work_changes(project, registry) do
      {:ok, root, config, facts, [{commit, parent}], 0}
    end
  end

  defp bounded_history_target(project, previous, registry, recovery_bases, original_error) do
    with {:ok, root, config, facts, chain} <- H.Scanner.history(project, nil, registry),
         {head, _} <- List.last(chain),
         {:ok, distance} <- H.Scanner.first_parent_distance(root, config, head, previous) do
      if distance == 0 do
        {:ok, root, config, facts, [], 0}
      else
        recover_history_target(root, config, head, distance, previous, facts, original_error)
      end
    else
      _ -> reconcile_history(project, previous, registry, recovery_bases, original_error)
    end
  end

  # Reconcile only when the independently validated current first-parent
  # window contains a fully admitted retained base. Never drop the old
  # frontier on an unknown gap, a moved HEAD, or a partial historical page.
  defp reconcile_history(project, previous, registry, bases, original_error) do
    with :ok <- permitted(registry, project),
         {:ok, root, config, _facts, chain} <- H.Scanner.history(project, nil, registry),
         {:ok, base, head} <- verified_recovery_base(root, config, chain, previous, bases),
         {:ok, ^root, ^config, _facts, []} <- H.Scanner.history(project, head, registry, head),
         :ok <- permitted(registry, project),
         :ok <- unchanged_scope(registry, project, root, config) do
      Trace.emit(:history_chain, %{
        component: :work,
        stage: :reconciliation,
        status: :candidate,
        project: project,
        frontier: previous,
        base: base,
        head: head,
        chain_count: length(chain)
      })

      {:reconcile, base, head}
    else
      failure ->
        reason =
          case failure do
            {:error, reason} -> reason
            _ -> :reconciliation_scope_changed
          end

        Trace.emit(:history_chain, %{
          component: :work,
          stage: :reconciliation,
          status: :blocked,
          project: project,
          frontier: previous,
          reason: reason
        })

        original_error
    end
  end

  @doc false
  def recovery_base(chain, previous, bases) do
    cond do
      chain == [] ->
        {:error, :no_current_history}

      Enum.any?(chain, fn {commit, _} -> commit == previous end) ->
        {:error, :frontier_still_reachable}

      true ->
        select_base(chain, bases)
    end
  end

  defp verified_recovery_base(root, config, chain, previous, bases) do
    case recovery_base(chain, previous, bases) do
      {:ok, _, _} = result ->
        result

      {:error, :no_verified_retained_base} ->
        {head, _} = List.last(chain)
        # Recent and indexed cold bases are ordered by retained recency.
        # Every proposed base is checked against this immutable observed HEAD.
        result =
          Enum.take(bases, 64)
          |> Enum.reduce([], fn base, acc ->
            verify_distance(root, config, head, base, acc)
          end)
          |> Enum.min(fn -> nil end)

        case result do
          {_, base} when base != previous -> {:ok, base, head}
          _ -> {:error, :no_verified_retained_base}
        end

      error ->
        error
    end
  end

  defp page_offset(_paths, nil), do: {:ok, 0}

  defp page_offset(paths, %{"paths" => count, "next" => offset}) do
    if length(paths) == count and is_integer(offset) and offset > 0 and offset < count,
      do: {:ok, offset},
      else: {:error, :history_page_changed}
  end

  defp commit_sample(project, root, config, {commit, parent}, paths, facts, registry, offset) do
    selected = paths |> Enum.sort() |> Enum.slice(offset, @commit_page_size)

    with {:ok, included} <- commit_patches(selected, project, root, config, commit, registry) do
      # Give each sampled path a useful excerpt rather than the first eight
      # paths competing for the whole commit's text budget.
      budget = max(1, div(3400, max(1, length(included))))

      parts =
        clip_patches(included, budget)

      examined = length(selected)
      remaining = length(paths) - offset - examined

      coverage = %{
        "paths" => length(paths),
        "included" => length(included),
        "withheld" => examined - length(included),
        "offset" => offset,
        "examined" => examined,
        "remaining" => remaining,
        "partial" =>
          offset > 0 or remaining > 0 or length(included) != examined or
            Enum.any?(parts, &elem(&1, 1))
      }

      header =
        "Historical commit change; first-parent comparison.\n" <>
          if(offset == 0 and remaining == 0,
            do: "Included #{coverage["included"]} of #{coverage["paths"]} changed paths.\n",
            else:
              "Commit page: #{offset + 1}-#{offset + examined} of #{length(paths)} paths; #{remaining} remaining.\n"
          )

      raw =
        IO.iodata_to_binary([
          header
          | Enum.map(included, fn {relative, patch} ->
              "Resource: " <> relative <> "\n" <> patch <> "\n"
            end)
        ])

      bounded = IO.iodata_to_binary([header | Enum.map(parts, &elem(&1, 0))])
      text = if byte_size(bounded) <= @project_excerpt_bytes, do: bounded, else: excerpt(bounded)
      complete = not coverage["partial"] and raw == text
      coverage = Map.put(coverage, "partial", not complete)

      sample = %{
        "application" => nil,
        "resource_id" => resource_id(project, "checkout-history"),
        "label" => "Committed checkout changes",
        "revision" => hash(text),
        "text" => text,
        "scan" => facts,
        "representation" => "git_commit",
        "complete" => complete,
        "content_sha256" => hash(raw),
        "commit" => commit,
        "parent" => parent,
        "coverage" => coverage
      }

      {:ok, sample}
    end
  end

  defp commit_patches(paths, project, root, config, commit, registry) do
    result =
      Enum.reduce_while(paths, {:ok, []}, fn relative, {:ok, included} ->
        case permitted(registry, project) do
          :ok ->
            read_patch(relative, project, root, config, commit, included)

          {:error, _} = error ->
            {:halt, error}
        end
      end)

    case result do
      {:ok, included} -> {:ok, Enum.reverse(included)}
      error -> error
    end
  end

  defp clip_commit(raw, limit) do
    half = div(limit, 2)
    first = raw |> binary_part(0, half) |> trim_utf8_end()
    last = raw |> binary_part(byte_size(raw) - half, half) |> trim_utf8_start()
    first <> "\n[omitted]\n" <> last
  end

  defp unchanged_scope(registry, project, root, config) do
    case GenServer.call(registry, {:lookup, project}, 2_000) do
      {:ok, ^root, ^config} -> :ok
      _ -> {:error, :work_scope_changed}
    end
  end

  defp tracked_diff(root, config, relative, facts) do
    if facts["staged"] > 0 do
      with {:ok, {staged, unstaged}} <- H.Scanner.split_diff(root, config, relative) do
        combine_diffs(staged, unstaged)
      end
    else
      H.Scanner.work_diff(root, config, relative)
    end
  end

  defp project_read(project, root, config, relative, :tracked, facts) do
    case tracked_diff(root, config, relative, facts) do
      {:ok, raw} when byte_size(raw) > 0 ->
        if String.valid?(raw) and String.contains?(raw, "\n@@"),
          do: project_sample(project, relative, "git_diff", raw, facts),
          else:
            project_sample(
              project,
              relative,
              "git_status",
              "Git reports a changed resource; no textual diff was available.",
              facts
            )

      {:ok, ""} ->
        project_read(project, root, config, relative, :untracked, facts)

      {:error, reason} ->
        # An unborn HEAD or unavailable diff can still have a valid excerpt.
        # Preserve both failure classes if neither acquisition succeeds.
        case project_read(project, root, config, relative, :untracked, facts) do
          {:ok, _} = sample -> sample
          {:error, read_reason} -> {:error, {:diff_and_read_failed, reason, read_reason}}
        end
    end
  end

  defp project_read(project, _root, _config, relative, :deleted, facts) do
    project_sample(
      project,
      relative,
      "git_status",
      "Git status reports a missing worktree file.",
      facts
    )
  end

  defp project_read(project, root, config, relative, :untracked, facts) do
    case H.Process.run(config.helper, ["--jarvis-work-excerpt", root, relative], timeout: 3_000) do
      {:ok, ""} ->
        project_sample(project, relative, "git_status", "Verified empty worktree file.", facts)

      {:ok, raw} ->
        project_sample(project, relative, "file_excerpt", raw, facts)

      error ->
        error
    end
  end

  @doc "Read one bounded fragment of an exact already observed resource, not a model-supplied operation."
  def acquire_investigation(project, frontier, registry, request) do
    Process.flag(:sensitive, true)
    path = request["label"]

    with true <- safe_project_path?(path) || {:error, :resource_withheld},
         :ok <- permitted(registry, project),
         {:ok, root, config, facts, []} <-
           H.Scanner.history(project, frontier, registry, frontier),
         {:ok, raw} <- investigation_read(root, config, facts, frontier, request),
         true <- safe_acquired?(raw) || {:error, :resource_withheld},
         digest = hash(raw),
         true <-
           (is_nil(request["expected_digest"]) or request["expected_digest"] == digest) ||
             {:error, :resource_changed},
         true <-
           (is_nil(request["digest"]) or request["digest"] == digest) ||
             {:error, :resource_changed},
         offset = request["offset"],
         true <-
           valid_offset?(offset, raw),
         text =
           raw
           |> binary_part(offset, min(@project_excerpt_bytes, byte_size(raw) - offset))
           |> trim_utf8_end(),
         true <- byte_size(text) > 0 || {:error, :invalid_chunk},
         :ok <- permitted(registry, project),
         :ok <- unchanged_scope(registry, project, root, config),
         {:ok, ^root, ^config, _, []} <- H.Scanner.history(project, frontier, registry, frontier) do
      {:ok,
       %{
         "application" => nil,
         "resource_id" => hash(request["id"] <> ":" <> Integer.to_string(offset)),
         "label" => path,
         "revision" => hash(text),
         "text" => text,
         "scan" => facts,
         "representation" => "git_context",
         "complete" => offset == 0 and byte_size(text) == byte_size(raw),
         "content_sha256" => digest,
         "anchor_id" => request["anchor"],
         "request_id" => request["id"],
         "commit" => request["commit"],
         "offset" => offset,
         "total_bytes" => byte_size(raw)
       }}
    else
      {:error, reason} -> {:error, Jarvis.Core.WorldModel.Investigation.reason(reason)}
      _ -> {:error, :resource_changed}
    end
  rescue
    _ -> {:error, :resource_unavailable}
  catch
    :exit, _ -> {:error, :resource_unavailable}
  end

  defp investigation_read(root, config, _facts, frontier, %{"commit" => commit, "label" => path})
       when is_binary(commit) do
    with {:ok, _} <- H.Scanner.first_parent_distance(root, config, frontier, commit),
         {:ok, paths} <- H.Scanner.commit_paths(root, config, commit),
         true <- path in paths || {:error, :resource_withheld} do
      H.Scanner.commit_diff(root, config, commit, path)
    end
  end

  defp investigation_read(root, config, facts, _frontier, %{
         "label" => path,
         "representation" => kind
       }) do
    read = fn ->
      if kind == "git_diff",
        do: tracked_diff(root, config, path, facts),
        else: H.Process.run(config.helper, ["--jarvis-work-excerpt", root, path], timeout: 3_000)
    end

    with {:ok, first} <- read.(),
         {:ok, second} <- read.(),
         true <- first == second || {:error, :resource_changed},
         do: {:ok, first}
  end

  defp read(helper, root, relative),
    do: H.Process.run(helper, ["--jarvis-work-read", root, relative], timeout: 3_000)

  defp hash(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  defp read_selected_paths(selected, project, registry, root, config, facts) do
    Enum.map(selected, &read_selected_path(&1, project, registry, root, config, facts))
  end

  defp recover_history_target(root, config, head, distance, previous, facts, original_error) do
    with {:ok, next} <- H.Scanner.ancestor_at(root, config, head, distance - 1),
         {:ok, ^previous} <- H.Scanner.parent_at(root, config, next) do
      {:ok, root, config, facts, [{next, previous}], distance - 1}
    else
      _ -> original_error
    end
  end

  defp select_base(chain, bases) do
    case Enum.find(Enum.reverse(chain), fn {commit, _} -> commit in bases end) do
      {base, _} -> {:ok, base, elem(List.last(chain), 0)}
      nil -> {:error, :no_verified_retained_base}
    end
  end

  defp verify_distance(root, config, head, base, acc) do
    case H.Scanner.first_parent_distance(root, config, head, base) do
      {:ok, distance} -> [{distance, base} | acc]
      _ -> acc
    end
  end

  defp clip_patches(included, budget) do
    Enum.map(included, fn {relative, raw} ->
      limit = max(1, budget - byte_size(relative) - 40)
      text = if byte_size(raw) <= limit, do: raw, else: clip_commit(raw, limit)
      {"Resource: " <> relative <> "\n" <> text <> "\n", text != raw}
    end)
  end

  defp collect_patch(result, relative, included, project, commit) do
    case result do
      {:ok, raw} ->
        if safe_acquired?(raw) and String.contains?(raw, "\n@@") do
          {:cont, {:ok, [{relative, raw} | included]}}
        else
          Trace.emit(:history_page, %{
            component: :work,
            stage: :patch,
            project: project,
            commit: commit,
            resource: resource_id(project, relative),
            status: :withheld,
            reason: :text_policy_or_no_hunk
          })

          {:cont, {:ok, included}}
        end

      {:error, :output_limit} ->
        Trace.emit(:history_page, %{
          component: :work,
          stage: :patch,
          project: project,
          commit: commit,
          resource: resource_id(project, relative),
          status: :withheld,
          reason: :output_limit
        })

        {:cont, {:ok, included}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp combine_diffs(staged, unstaged) do
    if staged == "",
      do: {:ok, unstaged},
      else:
        {:ok,
         "Staged (HEAD to index):\n" <>
           staged <> "\nUnstaged (index to worktree):\n" <> unstaged}
  end

  defp valid_offset?(offset, raw) do
    (is_integer(offset) and offset >= 0 and offset < byte_size(raw)) ||
      {:error, :invalid_chunk}
  end

  defp read_patch(relative, project, root, config, commit, included) do
    if safe_project_path?(relative) do
      result =
        Trace.with_context(%{resource: resource_id(project, relative)}, fn ->
          H.Scanner.commit_diff(root, config, commit, relative)
        end)

      collect_patch(result, relative, included, project, commit)
    else
      Trace.emit(:history_page, %{
        component: :work,
        stage: :patch,
        project: project,
        commit: commit,
        status: :withheld,
        reason: :resource_path_policy
      })

      {:cont, {:ok, included}}
    end
  end

  defp selection_status(samples, errors, paths) do
    cond do
      samples != [] and errors == [] -> :sample_admitted
      samples != [] -> {:partial_samples, length(samples), Enum.frequencies(errors)}
      paths == [] -> :no_changed_files
      errors != [] and Enum.all?(errors, &(&1 == :resource_withheld)) -> :resource_withheld
      errors != [] -> {:resource_unavailable, Enum.frequencies(errors)}
      true -> :resource_withheld
    end
  end

  defp read_history_page([], _, _, _, _, _, _, _), do: {:ok, nil, 0}

  defp read_history_page(
         [{commit, parent} | rest],
         project,
         registry,
         root,
         config,
         facts,
         progress,
         remaining
       ) do
    with {:ok, paths} <-
           H.Scanner.history_step(
             :commit_paths,
             H.Scanner.commit_paths(root, config, commit)
           ),
         {:ok, offset} <-
           H.Scanner.history_step(:page_position, page_offset(paths, progress)),
         :ok <- permitted(registry, project),
         {:ok, sample} <-
           H.Scanner.history_step(
             :commit_patch,
             commit_sample(
               project,
               root,
               config,
               {commit, parent},
               paths,
               facts,
               registry,
               offset
             )
           ),
         :ok <- permitted(registry, project),
         :ok <- unchanged_scope(registry, project, root, config) do
      coverage = sample["coverage"]

      Trace.emit(:history_page, %{
        component: :work,
        project: project,
        commit: commit,
        parent: parent,
        offset: offset,
        paths: coverage["paths"],
        examined: coverage["examined"],
        included: coverage["included"],
        withheld: coverage["withheld"],
        remaining: coverage["remaining"],
        partial: coverage["partial"],
        status: :acquired
      })

      {:ok, sample, remaining + length(rest)}
    end
  end

  defp read_selected_path({relative, kind}, project, registry, root, config, facts) do
    result =
      Trace.with_context(%{resource: resource_id(project, relative)}, fn ->
        with :ok <- permitted(registry, project) do
          project_read(project, root, config, relative, kind, facts)
        end
      end)

    Trace.emit(
      :history_page,
      Map.merge(Trace.outcome(result), %{
        component: :work,
        stage: :working_resource,
        project: project,
        resource: resource_id(project, relative),
        kind: kind
      })
    )

    result
  end
end
