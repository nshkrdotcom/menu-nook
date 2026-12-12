defmodule NookDesktop.JarvisHost.Product do
  @moduledoc "Readable projection of accepted checkout knowledge, not another memory store."
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis
  @history_stages ~w(lookup checkout policy status status_parse head revision_list chain tip commit_paths page_position commit_patch)a
  @history_reasons ~w(invalid_revision invalid_history history_discontinuity history_discontinuity_or_changed
    head_unavailable history_policy_denied invalid_commit_paths history_page_changed history_resource_denied
    history_acquisition_failed history_registry_unavailable work_permission_denied work_scope_changed
    invalid_native_root invalid_native_target command_limit pipe_setup child_start child_job child_timeout
    pipe_read output_limit child_failed output_write native_helper_failed timeout process_failed unavailable
    invalid_status invalid_git_status invalid_scan invalid_checkout checkout_unavailable checkout_history_full unsafe_config
    checkout_frontier_changed checkout_page_changed checkout_source_not_authorized storage_unavailable
    checkout_page_in_progress checkout_recovery_base_unretained checkout_backfill_changed checkout_backfill_no_progress checkout_history_byte_budget store_write_failed)a

  def records(view, target \\ nil) do
    view
    |> Map.get("interpretations", [])
    |> Enum.filter(fn row ->
      row["status"] == "accepted" and row["context"]["purpose"] == "interpret_work" and
        get_in(row, ["context", "evidence", Access.at(0), "data", "source_id"]) == "checkout" and
        is_nil(row["correction"]) and
        Jarvis.Core.WorldModel.Knowledge.checkout_context_related?(row["context"])
    end)
    |> Enum.sort_by(fn row ->
      commit = get_in(row, ["context", "evidence", Access.at(0), "data", "commit"])
      if is_binary(target) and commit == target, do: 0, else: 1
    end)
    |> Enum.take(3)
  end

  def entries do
    status = H.Checkout.status()
    projects = H.Registry.projects()

    Enum.map(if(status.paused, do: [], else: status.projects), fn id ->
      view =
        case H.World.frame(@server, id) do
          {:ok, view} -> view
          _ -> %{}
        end

      position =
        case Jarvis.checkout_position(@server, id) do
          {:ok, position} -> position
          _ -> %{}
        end

      target = get_in(position, ["coverage", "target"])

      %{
        id: id,
        label: Path.basename(projects[id] || "Project"),
        records: records(view, target),
        position: position,
        reconciliation: position["reconciliation"],
        status: status.results[id],
        model_available: is_binary(status.route)
      }
    end)
  end

  @doc "Classify live acquisition separately from retained model commentary."
  def progress(entry) do
    position = Map.get(entry, :position, %{})
    coverage = position["coverage"] || %{}
    status = Map.get(entry, :status)
    frontier = position["frontier"]

    history =
      case status do
        %{history: :current, observed_frontier: ^frontier} when is_binary(frontier) ->
          if is_nil(position["progress"]), do: "current", else: "advancing"

        %{history: {:committed, _, _}} ->
          "advancing"

        %{history: {:reconciled, _, _}} ->
          "advancing"

        nil ->
          "pending"

        _ ->
          "blocked"
      end

    tip =
      coverage_status(position, coverage, entry)

    working =
      working_status(status)

    %{history: history, tip: tip, working: working}
  end

  defp terminal_pages?(%{"page_states" => pages}) when is_list(pages) do
    outstanding = Enum.reject(pages, &(&1["status"] == "accepted"))

    outstanding != [] and
      Enum.all?(
        outstanding,
        &(&1["status"] in ~w(terminal corrected ambiguous_context evidence_expired interpretation_capacity))
      )
  end

  defp terminal_pages?(_), do: false

  @doc "Durable target attempt metadata remains available after worker traces expire."
  def target_status_message(%{position: %{"coverage" => %{"page_states" => pages} = coverage}}) do
    outstanding = Enum.reject(pages, &(&1["status"] == "accepted" and &1["recovered"] != true))

    if outstanding == [] do
      ""
    else
      details =
        Enum.map_join(outstanding, " | ", fn page -> format_attempts(page) end)

      "Target interpretation: scheduler=#{coverage["scheduler"] || "unknown"}, " <>
        "queue=#{coverage["queue_depth"] || 0}, active=#{coverage["active_count"] || 0}, " <>
        "cooldown=#{coverage["cooldown_ms"] || 0}ms. #{details}."
    end
  end

  def target_status_message(_), do: ""

  def position_message(entry) do
    position = Map.get(entry, :position, %{})
    coverage = position["coverage"] || %{}
    progress = progress(entry)
    frontier = short_revision(position["frontier"])
    target = short_revision(coverage["target"])

    examined =
      position_coverage(coverage)

    "History: #{progress.history}; frontier #{frontier}; target #{target}. " <>
      "#{examined}; #{coverage["accepted_pages"] || 0}/#{coverage["semantic_pages"] || 0} retained semantic pages accepted. " <>
      "Working scan: #{progress.working}. Last settled scan: #{scan_time(status_time(entry))}. " <>
      backfill_message(entry, position["backfill"]) <>
      " " <> longitudinal_message(entry)
  end

  def longitudinal_message(entry) do
    position = Map.get(entry, :position, %{})
    archive = position["archive"] || %{}
    older = position["older"] || %{}
    inv = position["investigations"] || %{}

    history =
      older_message(older)

    attention =
      investigation_message(inv)

    verification =
      verification_message(position)

    "#{history} Cold memory: #{archive["work"] || 0} work and #{archive["interpretation"] || 0} interpretation records. " <>
      "Follow-up reads: #{inv["complete"] || 0} complete, #{inv["pending"] || 0} in progress, #{inv["failed"] || 0} failed. #{attention}#{verification}"
  end

  defp backfill_message(
         entry,
         %{
           "status" => status,
           "incomplete_commits" => count,
           "work_samples" => used,
           "capacity" => capacity
         } = repair
       ) do
    # Only use a classification from a scan of this exact durable frontier.
    # Retained off-chain gaps remain counted and visible, not "complete".
    outside =
      repair_status(entry)

    candidates = repair["candidates"] || []
    {off_chain, eligible} = Enum.split_with(candidates, &(&1["commit"] in outside))

    status =
      if status == "pending" and off_chain != [] and eligible == [],
        do: "off_current_chain",
        else: status

    candidate =
      first_gap(eligible)

    failure =
      backfill_status(entry)

    deferred =
      if off_chain == [],
        do: "",
        else:
          "; #{length(off_chain)} outside observed first-parent chain (retained, not reacquired): " <>
            Enum.map_join(off_chain, ", ", &short_revision(&1["commit"]))

    pressure =
      if used >= capacity,
        do: "; retained work capacity exhausted; new material admission blocked",
        else: ""

    interpretation =
      case repair do
        %{"interpretation_count" => used, "interpretation_capacity" => total} ->
          "; #{used}/#{total} retained profile interpretation rows"

        _ ->
          ""
      end

    "Retained history repair: #{status}; #{count} incomplete revisions; #{used}/#{capacity} retained work rows#{interpretation}#{candidate}#{deferred}#{failure}#{pressure}."
  end

  defp backfill_message(_, _), do: "Retained history repair status unavailable."

  defp status_time(%{status: %{finished_at_ms: ms}}), do: ms
  defp status_time(_), do: nil

  defp scan_time(ms) when is_integer(ms),
    do: DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601()

  defp scan_time(_), do: "unknown"

  defp short_revision(value) when is_binary(value), do: String.slice(value, 0, 12)
  defp short_revision(_), do: "none"

  def message(%{model_available: false}),
    do: "Observing authorized changes; local interpretation is unavailable or disabled."

  def message(%{status: %{history: {:history_unavailable, reason}}}),
    do:
      "Some committed history is unavailable; coverage is incomplete (" <>
        history_category(reason) <> ")."

  def message(%{status: %{history: {:admission_failed, reason}}}),
    do:
      "Waiting to admit retained history; coverage is incomplete (" <>
        history_category(reason) <> ")."

  def message(%{status: %{history: {:reconciled, _, _}}}),
    do:
      "Committed history changed; resuming from a verified retained revision. Earlier evidence is retained."

  def message(%{status: %{history: {:committed, _, %{"remaining" => remaining}}}})
      when remaining > 0,
      do: "Learning committed history; more paths in this revision remain."

  def message(%{status: %{history: {:committed, remaining, _}}}) when remaining > 0,
    do: "Learning committed history; more revisions remain."

  def message(%{status: %{working: :no_changed_files}}),
    do: "No uncommitted changes observed at the last checkout scan."

  def message(%{status: %{working: {:admission_failed, reason}}}),
    do: "Working evidence admission blocked (" <> history_category(reason) <> ")."

  def message(%{status: %{working: {:working_tree_unavailable, _}}}),
    do: "Working-tree evidence is temporarily unavailable."

  def message(_), do: "Learning from authorized checkout changes."

  # Only report known stage and reason atoms, never arbitrary native output,
  # exception messages, absolute paths or repository contents.
  defp history_category({:history_stage, stage, reason}) when stage in @history_stages,
    do: Atom.to_string(stage) <> ": " <> history_category(reason)

  defp history_category(reason) when reason in @history_reasons, do: Atom.to_string(reason)

  defp history_category({:work_discovery, stage, reason})
       when stage in [
              :config,
              :status,
              :work_status,
              :lookup,
              :checkout,
              :status_parse,
              :work_status_parse
            ],
       do: Atom.to_string(stage) <> ": " <> history_category(reason)

  defp history_category({:work_discovery, _, _}), do: "work_discovery_unavailable"
  defp history_category({:work_discovery, _}), do: "work_discovery_unavailable"
  defp history_category({:git_status, _}), do: "git_status_unavailable"
  defp history_category(_), do: "unclassified_failure"

  def coverage(row) do
    anchor = get_in(row, ["context", "evidence", Access.at(0)]) || %{}
    data = anchor["data"] || %{}

    prefix =
      if is_binary(data["commit"]),
        do: "Commit " <> String.slice(data["commit"], 0, 12) <> ". ",
        else: ""

    description =
      path_coverage(data)

    prefix <> description
  end

  defp coverage_status(position, coverage, entry) do
    cond do
      not is_map(position["coverage"]) -> "unavailable"
      coverage["retained_pages"] in [nil, 0] -> "no-evidence"
      coverage["semantic_pages"] == 0 -> "no-evidence"
      coverage["accepted_pages"] == coverage["semantic_pages"] -> "accepted"
      not entry.model_available -> "unavailable"
      terminal_pages?(coverage) -> "blocked"
      true -> "pending"
    end
  end

  defp format_attempts(page) do
    attempts =
      Enum.map_join(page["attempts"], ", ", fn row ->
        "#{row["context"]} #{row["status"]} attempt #{row["attempts"]} (#{row["evidence_count"]} evidence rows)" <>
          if(row["reason"], do: " (#{row["reason"]})", else: "") <>
          if(row["created_at_ms"],
            do: " started #{scan_time(row["created_at_ms"])}",
            else: ""
          ) <>
          if(row["settled_at_ms"],
            do: " settled #{scan_time(row["settled_at_ms"])}",
            else: ""
          )
      end)

    state =
      if page["recovered"] == true,
        do: "accepted via page-local recovery",
        else: page["status"]

    "offset #{page["offset"] || "legacy"}, anchor #{page["anchor"]}: " <>
      "#{state}, queued=#{page["queued"] == true}, active=#{page["active"] == true}" <>
      if(page["candidate"], do: "; candidate #{page["candidate"]}", else: "") <>
      if(page["retry_due_at_ms"],
        do: "; retry due #{scan_time(page["retry_due_at_ms"])}",
        else: ""
      ) <>
      if(attempts == "", do: "; no durable attempts", else: "; " <> attempts)
  end

  defp position_coverage(coverage) do
    case coverage do
      %{"contiguous_examined" => n, "paths" => total}
      when is_integer(n) and is_integer(total) ->
        "#{n}/#{total} contiguous paths examined in retained evidence (#{coverage["included_in_prefix"] || 0} sampled, #{coverage["withheld_in_prefix"] || 0} withheld)"

      %{"legacy_sampling" => true} ->
        "legacy path sampling; exact examined coverage unknown"

      _ ->
        "retained path coverage unknown"
    end
  end

  defp investigation_message(inv) do
    cond do
      (inv["failed"] || 0) > 0 ->
        "Some follow-up reads could not be verified; do not treat missing content as understood."

      inv["next"] == true ->
        "Jarvis has an evidence-bound follow-up read queued."

      true ->
        "No additional clipped-resource read currently selected."
    end
  end

  defp repair_status(entry) do
    case Map.get(entry, :status) do
      %{history: :current, observed_frontier: frontier, off_chain: commits} ->
        if frontier == entry.position["frontier"], do: commits, else: []

      _ ->
        []
    end
  end

  defp path_coverage(data) do
    case data["coverage"] do
      %{
        "offset" => offset,
        "examined" => examined,
        "remaining" => remaining,
        "included" => included,
        "paths" => paths,
        "partial" => partial
      }
      when offset > 0 or remaining > 0 ->
        "Historical commit page: #{included} of #{examined} examined paths sampled; " <>
          "#{offset + examined} of #{paths} paths examined, #{remaining} remaining" <>
          if(partial, do: "; incomplete content coverage.", else: ".")

      %{"included" => included, "paths" => paths, "partial" => partial} ->
        "Historical commit change: #{included} of #{paths} paths sampled" <>
          if(partial, do: "; incomplete content coverage.", else: ".")

      _ ->
        completeness =
          if data["complete"],
            do: "Working change evidence",
            else: "Partial working change evidence"

        completeness <>
          " for " <>
          (data["label"] || "resource") <> "; retained observation, not verified current."
    end
  end

  defp working_status(status) do
    case status do
      %{working: :no_changed_files} -> "clean"
      %{working: :sample_admitted} -> "sampled"
      %{working: {:partial_samples, _, _}} -> "partial"
      nil -> "pending"
      _ -> "blocked"
    end
  end

  defp older_message(older) do
    case older["state"] do
      "complete" ->
        "Older first-parent traversal reached a root; withheld or clipped text remains explicitly separate."

      "pending" ->
        "Older traversal pending at #{short_revision(older["next"])} (offset #{older["offset"]})."

      "forgotten" ->
        "Earlier traversal stopped at the forgetting boundary."

      _ ->
        "Older traversal not established."
    end
  end

  defp backfill_status(entry) do
    case Map.get(entry, :status) do
      %{backfill: {:history_unavailable, reason}, backfill_commit: commit} ->
        "; last repair #{short_revision(commit)} blocked (" <> history_category(reason) <> ")"

      %{backfill: {:admission_failed, reason}, backfill_commit: commit} ->
        "; last repair #{short_revision(commit)} admission blocked (" <>
          history_category(reason) <> ")"

      _ ->
        ""
    end
  end

  defp verification_message(position) do
    case position["verification"] do
      %{"data" => %{"outcome" => "passed"}} ->
        " Executed qualification passed for this exact commit."

      %{"data" => %{"outcome" => "failed"}} ->
        " Executed qualification failed for this exact commit."

      _ ->
        " No executed qualification receipt for this exact revision."
    end
  end

  defp first_gap(eligible) do
    case List.first(eligible) do
      %{"commit" => commit, "paths" => paths, "next" => offset} ->
        "; first retained gap #{short_revision(commit)} at #{offset}/#{paths} paths"

      _ ->
        ""
    end
  end
end
