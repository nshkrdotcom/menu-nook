defmodule NookDesktop.JarvisHost.CollectionOverview do
  @moduledoc "Owner-facing collection summary. Presentation only; missing data is not zero."

  @groups [
    {"Windows and WSL files", ~w(windows-files ubuntu-files),
     "Watchexec notifications in selected folders. WSL collection is independent while the distribution runs. No file contents or historical inventory."},
    {"Ubuntu processes", ~w(ubuntu-processes),
     "Native executions and exits in the selected Ubuntu roots. No shell built-ins, arguments or output."},
    {"Windows processes", ~w(windows-processes),
     "Account-scoped native executions and termination observations. Project context when available. Sysmon and Windows auditing continue independently of Jarvis maintenance; raw command lines can remain in native Windows logs."}
  ]

  def render(status, targets, counts, review \\ []) do
    entries = Enum.sort_by(targets, fn {{_, _, kind}, target} -> {kind, scope(target)} end)
    known = Enum.flat_map(@groups, fn {_, kinds, _} -> kinds end)
    other = Enum.reject(entries, fn {{_, _, kind}, _} -> kind in known end)

    [
      "<div class='overview' aria-label='Collection overview'>",
      "<div class='overview-header'><div><p class='eyebrow'>Your workstation</p>",
      "<h2>What Jarvis is doing</h2></div><nav class='overview-nav' aria-label='Page controls'><a href='/jarvis'>Refresh</a><a href='#maintenance'>Manage recording</a></nav></div>",
      "<div class='overview-grid status-grid'>",
      collection_card(status),
      intelligence_card(status),
      "</div><section class='overview-card saved-summary'><h2>Saved evidence</h2>",
      saved_totals(entries, counts),
      "<p class='muted'>These are saved originals from the listed sources, not a count of everything you did.</p>",
      gap_notice(entries, counts),
      "</section>",
      review,
      "<h2 class='section-title'>What is being collected</h2>",
      "<p class='muted'>Selected scopes are not a promise of complete coverage.</p>",
      "<div class='overview-grid source-grid'>",
      Enum.map(@groups, fn {label, kinds, note} ->
        group_card(label, note, Enum.filter(entries, fn {{_, _, kind}, _} -> kind in kinds end), counts)
      end),
      if(other == [], do: [], else: group_card("Other selected sources", "Coverage depends on the individual enrollment.", other, counts)),
      "</div></div>"
    ]
  end

  defp collection_card(status) do
    {label, tone, note} = cond do
      status.host_paused and Map.get(status, :maintenance_ready, false) -> {"Maintenance ready", "neutral", "Admission is fenced, workers are closed and guest producer stop was confirmed."}
      status.host_paused -> {"Pause requested", "attention", "Durable intent, writer drain or guest shutdown is not yet confirmed. Maintenance is unavailable."}
      status.phase == :armed -> {"Admission armed", "neutral", "Source workers may be opening or unavailable. Watch registration and startup coverage are best effort, not confirmed by an active unit."}
      true -> {"Collection unavailable", "attention", "No active admission authority."}
    end
    ["<section class='overview-card'><h2>Collection</h2>", state(label, tone), "<p>", e(note), "</p><p class='muted'>Guest units (last observed transition): ", e(to_string(Map.get(status, :guest_state, :unknown))), "</p></section>"]
  end

  defp intelligence_card(status) do
    interpretation = Map.get(status, :interpret)
    memory = Map.get(status, :memory)

    {label, note} =
      if interpretation == false and memory == false do
        {"Recorder mode", "AI interpretation and local memory are off. Jarvis is not yet a personal assistant."}
      else
        {"Limited understanding", "Configuration alone does not establish that Jarvis can understand or answer questions about your work."}
      end

    ["<section class='overview-card'><h2>Assistant</h2>", state(label, "neutral"),
     "<p>", e(note), "</p><p class='muted'>Interpretation: ", e(flag(interpretation)),
     " &middot; Local memory: ", e(flag(memory)), "</p></section>"]
  end

  defp flag(true), do: "Enabled"
  defp flag(false), do: "Off"
  defp flag(_), do: "Unknown"

  defp saved_totals([], _), do: "<p>Source counts are unavailable or no sources are enrolled.</p>"

  defp saved_totals(entries, counts) do
    case totals(entries, counts) do
      {:ok, total, recent} ->
        ["<div class='metric-grid'><div><strong>", number(total), "</strong><span>Saved originals</span></div>",
         "<div><strong>", number(recent), "</strong><span>Saved in the last 15 minutes</span></div>",
         "<div><strong>", number(length(entries)), "</strong><span>Selected sources</span></div></div>"]

      :unavailable ->
        "<p>Saved counts are unavailable for one or more sources. No complete total can be shown.</p>"
    end
  end

  defp gap_notice(entries, counts) do
    if Enum.any?(entries, fn {key, _} ->
         case counts[key] do
           %{gaps: gaps} -> Enum.any?(gaps, fn {reason, n} -> reason not in ["checkpoint"] and n > 0 end)
           _ -> false
         end
       end) do
      "<p class='muted'>Recorded coverage interruptions mean the saved history may be incomplete. <a href='#collection-diagnostics'>Technical details</a></p>"
    else
      []
    end
  end

  defp group_card(label, note, entries, counts) do
    [
      "<section class='overview-card group-card'><h3>", e(label), "</h3><p>", e(note), "</p>",
      case totals(entries, counts) do
        {:ok, total, recent} when entries != [] ->
          ["<p class='group-total'><strong>", number(total), "</strong> saved &middot; <strong>",
           number(recent), "</strong> saved in last 15 min</p>"]

        _ ->
          if(entries == [], do: "<p>No selected source shown.</p>", else: "<p>Saved counts unavailable.</p>")
      end,
      if(entries == [], do: [], else: scope_details(entries, counts)),
      "</section>"
    ]
  end

  defp scope_details(entries, counts) do
    paths = entries |> Enum.map(fn {_, target} -> scope(target) end) |> Enum.uniq() |> Enum.sort()

    preview =
      if length(paths) <= 3 do
        ["<ul class='scope-preview' aria-label='Selected scopes'>",
         Enum.map(paths, fn path -> ["<li>", e(path), "</li>"] end), "</ul>"]
      else
        ["<p class='muted'>", number(length(paths)), " selected scopes.</p>"]
      end

    [preview, "<details class='scope-details'><summary>Per-source details (", number(length(entries)),
     ")</summary><ul class='scope-list'>", Enum.map(entries, &scope_row(&1, counts)), "</ul></details>"]
  end

  defp scope_row({{_, _, kind} = key, target}, counts) do
    ["<li><strong>", e(source_label(kind)), "</strong><span class='scope-path'>", e(scope(target)),
     "</span><small>", source_counts(counts[key]), "</small></li>"]
  end

  defp source_label("ubuntu-processes"), do: "Ubuntu processes"
  defp source_label("windows-processes"), do: "Windows processes"
  defp source_label("windows-files"), do: "Windows filesystem"
  defp source_label("ubuntu-files"), do: "WSL filesystem"
  defp source_label(_), do: "Selected integration"

  @doc "Translate a recorded evidence kind, without claiming intent or a specific action."
  def event_label("filesystem.events"), do: "Filesystem observation"
  def event_label("process.events"), do: "Process lifecycle observation"
  def event_label(_), do: "Other retained record"

  defp scope(target) do
    [target["distribution"], target["root"] || target["origin"] || target["application"] || target["account"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp totals(entries, counts) do
    Enum.reduce_while(entries, {:ok, 0, 0}, fn {key, _}, {:ok, total, recent} ->
      case counts[key] do
        %{total: t, recent: r} when is_integer(t) and is_integer(r) -> {:cont, {:ok, total + t, recent + r}}
        _ -> {:halt, :unavailable}
      end
    end)
  end

  defp source_counts(%{total: total, recent: recent}),
    do: [number(total), " saved &middot; ", number(recent), " saved in last 15 min"]

  defp source_counts(_), do: "Saved counts unavailable"

  defp state(label, tone), do: ["<p class='state ", tone, "'>", e(label), "</p>"]


  defp number(n) when is_integer(n), do: Regex.replace(~r/\B(?=(\d{3})+(?!\d))/, Integer.to_string(n), ",")
  defp number(_), do: "Unavailable"

  defp e(value), do: Phoenix.HTML.html_escape(to_string(value)) |> Phoenix.HTML.safe_to_string()
end
