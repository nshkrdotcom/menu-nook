defmodule NookDesktop.JarvisHost.CollectionOverview do
  @moduledoc "Owner-facing collection summary. Presentation only; missing data is not zero."

  @groups [
    {"Windows files", ~w(windows-files),
     "File names and changes in selected folders, not the contents of every file."},
    {"Ubuntu processes", ~w(ubuntu-processes),
     "Native executions and exits in the selected Ubuntu roots. No shell built-ins, arguments or output."},
    {"Windows processes", ~w(windows-processes),
     "Account-scoped native executions and termination observations. Project context when available. Sysmon and Windows auditing continue independently of Jarvis maintenance; raw command lines can remain in native Windows logs."},
    {"Chrome", ~w(chrome-navigation chrome-interaction chrome-document),
     "Only selected, armed Chrome tabs and approved sites. Not your full browsing history."},
    {"Documents", ~w(notepad file-revisions),
     "Selected document text and bounded text revisions. Not all open documents."},
    {"Git and development tools", ~w(git agents runs gh),
     "Git status and instrumented tool activity. Not complete diffs, conversations or command history."}
  ]

  def render(status, targets, counts, desktop, now_ms, review \\ []) do
    entries = Enum.sort_by(targets, fn {{_, _, kind}, target} -> {kind, scope(target)} end)
    guest = Enum.filter(entries, fn {{_, _, kind}, _} -> kind == "ubuntu-files" end)
    known = ["ubuntu-files" | Enum.flat_map(@groups, fn {_, kinds, _} -> kinds end)]
    other = Enum.reject(entries, fn {{_, _, kind}, _} -> kind in known end)
    flags = field(desktop, :configured) || %{}

    [
      "<div class='overview' aria-label='Collection overview'>",
      "<div class='overview-header'><div><p class='eyebrow'>Your workstation</p>",
      "<h2>What Jarvis is doing</h2></div><nav class='overview-nav' aria-label='Page controls'><a href='/jarvis'>Refresh</a><a href='#maintenance'>Manage recording</a></nav></div>",
      "<div class='overview-grid status-grid'>",
      desktop_card(status, desktop),
      intelligence_card(flags),
      "</div><section class='overview-card saved-summary'><h2>Saved evidence</h2>",
      saved_totals(entries, counts),
      "<p class='muted'>These are saved originals from the listed sources, not a count of everything you did. Windows desktop replay is stored separately.</p>",
      gap_notice(entries, counts),
      "</section>",
      review,
      "<h2 class='section-title'>What is being collected</h2>",
      "<p class='muted'>Selected scopes are not a promise of complete coverage.</p>",
      guest_card(guest, status, counts, now_ms),
      "<div class='overview-grid source-grid'>",
      Enum.map(@groups, fn {label, kinds, note} ->
        group_card(label, note, Enum.filter(entries, fn {{_, _, kind}, _} -> kind in kinds end), counts)
      end),
      if(other == [], do: [], else: group_card("Other selected sources", "Coverage depends on the individual enrollment.", other, counts)),
      "</div></div>"
    ]
  end

  defp desktop_card(status, desktop) do
    recorder = field(desktop, :replay) || %{}
    flags = field(desktop, :configured) || %{}
    age = field(desktop, :sample_age_ms)

    {label, tone, note} =
      cond do
        status.host_paused ->
          {"Maintenance mode", "neutral", "Finish maintenance below to resume recording."}

        status.phase != :armed or field(desktop, :state) in [:disconnected, "disconnected"] or
            not is_integer(age) or age < 0 or age > 2_000 ->
          {"Desktop status unavailable", "attention", "Windows recording is not confirmed. Independent Ubuntu collection may continue."}

        field(flags, :retain) == false ->
          {"Desktop retention off", "neutral", "Desktop activity is not being retained under the current configuration."}

        field(flags, :retain) == true and field(recorder, :state) in [:recording, "recording"] ->
          {"Recording", "good", "Window and input activity signals are being recorded. This is not a recording of all screen text or conversations."}

        true ->
          {"Desktop recording not confirmed", "attention", "Open technical details to inspect the last recorder status."}
      end

    ["<section class='overview-card'><h2>Windows desktop</h2>", state(label, tone),
     "<p>", e(note), "</p>",
     if(is_integer(field(recorder, :known_lost)) and field(recorder, :known_lost) > 0,
       do: "<p class='muted'>The recorder has reported lost observations.</p>", else: []),
     "</section>"]
  end

  defp intelligence_card(flags) do
    interpretation = field(flags, :interpret)
    memory = field(flags, :memory)

    {label, note} =
      if interpretation == false and memory == false do
        {"Recorder mode", "Desktop AI interpretation and local memory are off. Jarvis is not yet a personal assistant."}
      else
        {"Limited understanding", "Configuration alone does not establish that Jarvis can understand or answer questions about your work."}
      end

    ["<section class='overview-card'><h2>Assistant</h2>", state(label, "neutral"),
     "<p>", e(note), "</p><p class='muted'>Desktop interpretation: ", e(flag(interpretation)),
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

  defp guest_card(entries, status, counts, now_ms) do
    [
      "<section class='overview-card guest-card'><h3>Ubuntu / WSL files</h3>",
      "<p class='muted'>File names and metadata, not project contents. Collection can continue independently while Ubuntu is running and authorized.</p>",
      if(entries == [], do: "<p>No WSL filesystem enrollment shown.</p>", else: []),
      Enum.map(entries, fn {key, target} ->
        health = Map.get(status.guest_health, key)
        {label, tone, show_counts} = guest_state(status, target, health, now_ms)

        ["<div class='guest-row'><div class='guest-identity'><strong>", e(scope(target)),
         "</strong>", state(label, tone), "</div>",
         if(show_counts,
           do: ["<div class='guest-metrics'><span><strong>", number(health.inventory), "</strong> files inventoried</span>",
                "<span><strong>", number(health.pending), "</strong> awaiting delivery</span></div>"],
           else: []),
         "<p class='muted compact'>", source_counts(counts[key]), "</p></div>"]
      end),
      "<p class='muted compact'>Inventory catches observed file states; it can miss short-lived changes. A caught-up queue does not prove complete coverage.</p></section>"
    ]
  end

  defp guest_state(%{host_paused: true}, _, _, _), do: {"Maintenance mode", "neutral", false}

  defp guest_state(_, %{"collection_mode" => :unavailable}, _, _),
    do: {"Guest authorization unavailable", "attention", false}

  defp guest_state(_, %{"collection_mode" => mode}, _, _) when mode != :independent,
    do: {"Guest authorization unavailable", "attention", false}

  defp guest_state(_, _, %{state: state, sampled_ms: sampled} = health, now)
       when state in ["ready", "degraded"] and is_integer(sampled) and sampled <= now and
              now - sampled <= 15_000 do
    age = if is_integer(health.last_scan_us), do: now * 1_000 - health.last_scan_us

    cond do
      health.issue == "queue_pressure" and is_nil(health.last_scan_us) ->
        {"Initial inventory in progress; waiting for delivery", "attention", true}

      health.issue == "queue_pressure" ->
        {"Waiting for delivery capacity", "attention", true}

      state == "degraded" ->
        {"Inventory needs attention; see technical details", "attention", true}

      not is_integer(age) or age < 0 or age > 90_000_000 ->
        {"Last completed scan not current", "attention", true}

      health.pending > 0 ->
        {"Transferring saved observations", "neutral", true}

      true ->
        {"Caught up with last scan", "good", true}
    end
  end

  defp guest_state(_, _, _, _), do: {"Guest status unavailable or out of date", "attention", false}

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
  defp source_label("chrome-navigation"), do: "Chrome navigation"
  defp source_label("chrome-interaction"), do: "Chrome interactions"
  defp source_label("chrome-document"), do: "Chrome document text"
  defp source_label("notepad"), do: "Notepad"
  defp source_label("file-revisions"), do: "Text revisions"
  defp source_label("git"), do: "Git status"
  defp source_label("gh"), do: "GitHub CLI"
  defp source_label("agents"), do: "Development agents"
  defp source_label("runs"), do: "Development runs"
  defp source_label(_), do: "Selected integration"

  @doc "Translate a recorded evidence kind, without claiming intent or a specific action."
  def event_label("filesystem.events"), do: "Filesystem observation"
  def event_label("filesystem.content"), do: "File text revision"
  def event_label("process.events"), do: "Process lifecycle observation"
  def event_label("browser.navigation"), do: "Browser navigation observation"
  def event_label("browser.interaction"), do: "Browser interaction observation"
  def event_label("browser.document"), do: "Browser document observation"
  def event_label("desktop.document"), do: "Document observation"
  def event_label("desktop.explorer"), do: "Explorer observation"
  def event_label("desktop.measured"), do: "Desktop activity observation"
  def event_label("desktop.lifecycle"), do: "Desktop recording lifecycle"
  def event_label("editor.change"), do: "Editor change"
  def event_label("repository.events"), do: "Repository observation"
  def event_label("runner.events"), do: "Development run observation"
  def event_label("agent.events"), do: "Development agent observation"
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

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp number(n) when is_integer(n), do: Regex.replace(~r/\B(?=(\d{3})+(?!\d))/, Integer.to_string(n), ",")
  defp number(_), do: "Unavailable"

  defp e(value), do: Phoenix.HTML.html_escape(to_string(value)) |> Phoenix.HTML.safe_to_string()
end
