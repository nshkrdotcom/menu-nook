defmodule NookDesktop.JarvisHost.Product do
  @moduledoc "Readable projection of accepted checkout knowledge, not another memory store."
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis
  @compile {:no_warn_undefined, [Jarvis, Jarvis.Core.WorldModel.Knowledge]}
  @history_stages ~w(lookup checkout policy status status_parse head revision_list chain tip commit_paths page_position commit_patch)a
  @history_reasons ~w(invalid_revision invalid_history history_discontinuity history_discontinuity_or_changed
    head_unavailable history_policy_denied invalid_commit_paths history_page_changed history_resource_denied
    history_acquisition_failed history_registry_unavailable work_permission_denied work_scope_changed
    invalid_native_root invalid_native_target command_limit pipe_setup child_start child_job child_timeout
    pipe_read output_limit child_failed output_write native_helper_failed timeout process_failed unavailable
    invalid_status invalid_git_status invalid_scan invalid_checkout checkout_unavailable checkout_history_full unsafe_config
    checkout_frontier_changed checkout_page_changed checkout_source_not_authorized storage_unavailable
    checkout_page_in_progress checkout_recovery_base_unretained store_write_failed)a

  def records(view) do
    view
    |> Map.get("interpretations", [])
    |> Enum.filter(fn row ->
      row["status"] == "accepted" and row["context"]["purpose"] == "interpret_work" and
        get_in(row, ["context", "evidence", Access.at(0), "data", "source_id"]) == "checkout" and
        is_nil(row["correction"]) and
        Jarvis.Core.WorldModel.Knowledge.checkout_context_related?(row["context"])
    end)
    |> Enum.take(3)
  end

  def entries do
    status = H.Checkout.status()
    projects = H.Registry.projects()
    Enum.map(status.projects, fn id ->
      view = case H.World.frame(@server, id) do
        {:ok, view} -> view
        _ -> %{}
      end
      reconciliation = case Jarvis.checkout_position(@server, id) do
        {:ok, position} -> position["reconciliation"]
        _ -> nil
      end
      %{id: id, label: Path.basename(projects[id] || "Project"), records: records(view),
        reconciliation: reconciliation, status: status.results[id], model_available: is_binary(status.route)}
    end)
  end

  def message(%{model_available: false}), do: "Observing authorized changes; local interpretation is unavailable or disabled."
  def message(%{status: %{history: {:history_unavailable, reason}}}),
    do: "Some committed history is unavailable; coverage is incomplete (" <> history_category(reason) <> ")."
  def message(%{status: %{history: {:admission_failed, reason}}}),
    do: "Waiting to admit retained history; coverage is incomplete (" <> history_category(reason) <> ")."
  def message(%{status: %{history: {:reconciled, _, _}}}),
    do: "Committed history changed; resuming from a verified retained revision. Earlier evidence is retained."
  def message(%{status: %{history: {:committed, _, %{"remaining" => remaining}}}}) when remaining > 0,
    do: "Learning committed history; more paths in this revision remain."
  def message(%{status: %{history: {:committed, remaining, _}}}) when remaining > 0,
    do: "Learning committed history; more revisions remain."
  def message(%{status: %{working: :no_changed_files}}), do: "No uncommitted changes observed at the last checkout scan."
  def message(%{status: %{working: {:working_tree_unavailable, _}}}), do: "Working-tree evidence is temporarily unavailable."
  def message(_), do: "Learning from authorized checkout changes."

  # Only report known stage and reason atoms, never arbitrary native output,
  # exception messages, absolute paths or repository contents.
  defp history_category({:history_stage, stage, reason}) when stage in @history_stages,
    do: Atom.to_string(stage) <> ": " <> history_category(reason)
  defp history_category(reason) when reason in @history_reasons, do: Atom.to_string(reason)
  defp history_category({:work_discovery, stage, reason}) when stage in [:config, :status, :work_status, :lookup, :checkout, :status_parse, :work_status_parse],
    do: Atom.to_string(stage) <> ": " <> history_category(reason)
  defp history_category({:work_discovery, _, _}), do: "work_discovery_unavailable"
  defp history_category({:work_discovery, _}), do: "work_discovery_unavailable"
  defp history_category({:git_status, _}), do: "git_status_unavailable"
  defp history_category(_), do: "unclassified_failure"

  def coverage(row) do
    anchor = get_in(row, ["context", "evidence", Access.at(0)]) || %{}
    data = anchor["data"] || %{}
    prefix = if is_binary(data["commit"]), do: "Commit " <> String.slice(data["commit"], 0, 12) <> ". ", else: ""
    description = case data["coverage"] do
      %{"offset" => offset, "examined" => examined, "remaining" => remaining,
        "included" => included, "paths" => paths, "partial" => partial}
          when offset > 0 or remaining > 0 ->
        "Historical commit page: #{included} of #{examined} examined paths sampled; " <>
          "#{offset + examined} of #{paths} paths examined, #{remaining} remaining" <>
          if(partial, do: "; incomplete content coverage.", else: ".")
      %{"included" => included, "paths" => paths, "partial" => partial} ->
        "Historical commit change: #{included} of #{paths} paths sampled" <>
          if(partial, do: "; incomplete content coverage.", else: ".")
      _ ->
        completeness = if data["complete"], do: "Working change evidence", else: "Partial working change evidence"
        completeness <> " for " <> (data["label"] || "resource") <> "; retained observation, not verified current."
    end
    prefix <> description
  end
end
