defmodule NookDesktop.JarvisHost.Product do
  @moduledoc "Readable projection of accepted checkout knowledge, not another memory store."
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis

  def records(view) do
    view
    |> Map.get("interpretations", [])
    |> Enum.filter(fn row ->
      row["status"] == "accepted" and row["context"]["purpose"] == "interpret_work" and
        get_in(row, ["context", "evidence", Access.at(0), "data", "source_id"]) == "checkout" and
        is_nil(row["correction"])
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
      %{label: Path.basename(projects[id] || "Project"), records: records(view),
        status: status.results[id], model_available: is_binary(status.route)}
    end)
  end

  def message(%{model_available: false}), do: "Observing authorized changes; local interpretation is unavailable or disabled."
  def message(%{status: %{history: {:history_unavailable, _}}}), do: "Some committed history is unavailable; current coverage is incomplete."
  def message(%{status: %{history: {:admission_failed, _}}}), do: "Waiting to admit retained history; coverage is incomplete."
  def message(%{status: %{history: {:committed, _, %{"remaining" => remaining}}}}) when remaining > 0,
    do: "Learning committed history; more paths in this revision remain."
  def message(%{status: %{history: {:committed, remaining, _}}}) when remaining > 0,
    do: "Learning committed history; more revisions remain."
  def message(%{status: %{working: :no_changed_files}}), do: "No uncommitted changes observed at the last checkout scan."
  def message(%{status: %{working: {:working_tree_unavailable, _}}}), do: "Working-tree evidence is temporarily unavailable."
  def message(_), do: "Learning from authorized checkout changes."

  def coverage(row) do
    data = get_in(row, ["context", "evidence", Access.at(0), "data"]) || %{}
    case data["coverage"] do
      %{"offset" => offset, "examined" => examined, "remaining" => remaining,
        "included" => included, "paths" => paths, "partial" => partial}
          when offset > 0 or remaining > 0 ->
        "Historical commit page: #{included} of #{examined} examined paths sampled; " <>
          "#{offset + examined} of #{paths} paths examined, #{remaining} remaining" <>
          if(partial, do: "; incomplete content coverage.", else: ".")
      %{"included" => included, "paths" => paths, "partial" => partial} ->
        "Historical commit change: #{included} of #{paths} paths sampled" <>
          if(partial, do: "; incomplete content coverage.", else: ".")
      _ -> if(data["complete"], do: "Working change evidence.", else: "Partial working change evidence.")
    end
  end
end
