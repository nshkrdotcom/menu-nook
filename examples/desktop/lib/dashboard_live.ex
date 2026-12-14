defmodule NookDesktop.DashboardLive do
  use Phoenix.LiveView, layout: false
  alias NookDesktop.CaptureStore

  @categories ~w(ALL KEY CLICK WHEEL MOVE FOCUS TITLE GEOM CLIP SESS/POWER/DISP)
  @system_types ~w(SESS POWER DISP)
  @event_types ~w(KEY CLICK WHEEL MOVE FOCUS TITLE GEOM CLIP) ++ @system_types
  @row_limit 200
  @paired Mix.target() == :host

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      :ok = CaptureStore.subscribe()
      Process.send_after(self(), :tick, 1_000)
    end

    {rows, stats} = CaptureStore.snapshot()

    socket =
      socket
      |> assign(
        paired: @paired,
        categories: @categories,
        event_types: @event_types,
        row_limit: @row_limit,
        category: "ALL",
        hide_move: true,
        app: "",
        paused_rows: nil,
        stats: stats,
        runtime: runtime(),
        rate: 0.0,
        rate_sample: {System.monotonic_time(:millisecond), stats.total}
      )
      |> stream_configure(:events, dom_id: &"capture-#{&1.id}")
      |> reset_rows(rows)

    {:ok, socket}
  end

  @impl true
  def handle_event("category", %{"type" => type}, socket) when type in @categories do
    {:noreply, socket |> assign(:category, type) |> reload_rows()}
  end

  def handle_event("app", %{"app" => app}, socket) do
    {:noreply, socket |> assign(:app, app) |> reload_rows()}
  end

  def handle_event("reset_filters", _params, socket) do
    {:noreply, socket |> assign(category: "ALL", app: "") |> reload_rows()}
  end

  def handle_event("toggle_move", _params, socket) do
    {:noreply, socket |> update(:hide_move, &(!&1)) |> reload_rows()}
  end

  def handle_event("toggle_pause", _params, %{assigns: %{paused_rows: nil}} = socket) do
    {rows, stats} = CaptureStore.snapshot()

    {:noreply, socket |> assign(paused_rows: rows, stats: stats) |> reset_rows(rows)}
  end

  def handle_event("toggle_pause", _params, socket) do
    {:noreply, socket |> assign(:paused_rows, nil) |> reload_rows()}
  end

  def handle_event("clear", _params, socket) do
    :ok = CaptureStore.clear()
    {:noreply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:capture_batch, rows, stats}, socket) do
    if stats.revision > socket.assigns.stats.revision do
      restarted? = stats.generation != socket.assigns.stats.generation
      socket = assign(socket, :stats, stats)

      case {restarted?, socket.assigns.paused_rows} do
        {true, nil} ->
          {:noreply, reload_rows(socket)}

        {true, _paused_rows} ->
          {:noreply, socket |> assign(:paused_rows, []) |> reset_rows([])}

        {false, nil} ->
          rows = Enum.filter(rows, &matches?(&1, socket.assigns))
          {:noreply, stream(socket, :events, rows, at: 0, limit: @row_limit)}

        {false, _paused_rows} ->
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:capture_clear, stats}, socket) do
    if stats.revision > socket.assigns.stats.revision do
      paused_rows = if is_nil(socket.assigns.paused_rows), do: nil, else: []
      {:noreply, socket |> assign(stats: stats, paused_rows: paused_rows) |> reset_rows([])}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:tick, socket) do
    now = System.monotonic_time(:millisecond)
    {previous, last_total} = socket.assigns.rate_sample
    total = socket.assigns.stats.total
    rate = max(total - last_total, 0) * 1_000 / max(now - previous, 1)
    Process.send_after(self(), :tick, 1_000)
    {:noreply, assign(socket, rate: rate, rate_sample: {now, total}, runtime: runtime())}
  end

  defp reload_rows(%{assigns: %{paused_rows: rows}} = socket) when is_list(rows),
    do: reset_rows(socket, rows)

  defp reload_rows(socket) do
    {rows, stats} = CaptureStore.snapshot()
    socket |> assign(:stats, stats) |> reset_rows(rows)
  end

  defp reset_rows(socket, rows) do
    rows =
      rows
      |> Enum.reverse()
      |> Stream.filter(&matches?(&1, socket.assigns))
      |> Enum.take(@row_limit)

    stream(socket, :events, rows, reset: true)
  end

  defp matches?(row, %{app: app, category: category, hide_move: hide_move}) do
    (app == "" or row.app == app) and
      ((category == "ALL" and (row.type != "MOVE" or !hide_move)) or
         category == row.type or
         (category == "SESS/POWER/DISP" and row.type in @system_types))
  end

  defp runtime do
    {uptime, _} = :erlang.statistics(:wall_clock)

    %{
      pid: System.pid(),
      uptime: div(uptime, 1_000),
      processes: :erlang.system_info(:process_count),
      memory: :erlang.memory(:total) / 1_048_576,
      connected: pipe_connected?()
    }
  end

  defp pipe_connected? do
    Nook.CapturePipe.connected?(NookDesktop.CapturePipe)
  catch
    :exit, _ -> false
  end

  defp input_age(%{connected: true}, last_input, now) when is_integer(last_input),
    do: "#{div(max(now - last_input, 0), 1_000)}s ago"

  defp input_age(_, _, _), do: "—"

  defp top_apps(apps) do
    Enum.sort_by(apps, fn {name, app} -> {-app.total, name} end) |> Enum.take(10)
  end

  defp timestamp(utc_ms, boot_ms, format \\ "%Y-%m-%d %H:%M:%S")

  defp timestamp(utc_ms, boot_ms, format) when is_integer(utc_ms) do
    case DateTime.from_unix(utc_ms, :millisecond) do
      {:ok, time} -> Calendar.strftime(time, format) <> "." <> milliseconds(utc_ms)
      {:error, _} -> timestamp(nil, boot_ms, format)
    end
  end

  defp timestamp(_, boot_ms, _) when is_integer(boot_ms),
    do: "Boot + " <> :erlang.float_to_binary(boot_ms / 1_000, decimals: 3) <> " s"

  defp timestamp(_, _, _), do: "—"

  defp milliseconds(ms),
    do: ms |> Integer.mod(1_000) |> Integer.to_string() |> String.pad_leading(3, "0")

  @impl true
  def render(assigns) do
    ~H"""
    <main>
      <header class="heading">
        <div class="identity">
          <span class="brand">Menu Nook</span>
          <h1>Desktop capture</h1>
          <a :if={@paired} href="/activity-lab">Activity Lab</a>
        </div>
        <p class="runtime" aria-label="BEAM runtime">
          <span>PID <b>{@runtime.pid}</b></span>
          <span>Uptime <b>{@runtime.uptime}s</b></span>
          <span>Procs <b>{@runtime.processes}</b></span>
          <span>RAM <b>{:erlang.float_to_binary(@runtime.memory, decimals: 1)} MiB</b></span>
        </p>
        <div class="health">
          <span id="pipe-status" class="connection" data-connected={to_string(@runtime.connected)}>
            {if @runtime.connected, do: "Pipe connected", else: "Pipe disconnected"}
          </span>
          <span class="connection reconnect">Reconnecting</span>
        </div>
      </header>

      <dl class="metrics">
        <div>
          <dt>Last input</dt>
          <dd id="last-input" title="Time since the last observed keyboard or mouse event">
            {input_age(@runtime, @stats.last_input_at, elem(@rate_sample, 0))}
          </dd>
        </div>
        <div><dt>Events / sec</dt><dd id="event-rate">{:erlang.float_to_binary(@rate, decimals: 1)}</dd></div>
        <div><dt>Total captured</dt><dd id="event-total">{@stats.total}</dd></div>
        <div><dt>Active app</dt><dd id="active-app" title={@stats.active_app}>{@stats.active_app || "—"}</dd></div>
        <div>
          <dt>Missed events</dt>
          <dd id="missed-events" data-missed={@stats.missed}>
            {if @stats.source_tracked or @stats.missed > 0, do: @stats.missed, else: "—"}
          </dd>
        </div>
      </dl>
      <p :if={@stats.missed > 0} class="capture-warning" role="status">
        {@stats.missed} events were skipped before reaching the dashboard.
      </p>
      <p :if={@stats.tray_restarts > 0} class="hint" id="tray-restarts">
        Tray restarts detected: {@stats.tray_restarts}. Event sequences restart with the tray.
      </p>

      <div class="controls">
        <div class="filters" role="group" aria-label="Event category">
          <button
            :for={type <- @categories}
            type="button"
            phx-click="category"
            phx-value-type={type}
            data-kind={if type == "SESS/POWER/DISP", do: "SYSTEM", else: type}
            aria-label={if type == "SESS/POWER/DISP", do: "System events: session, power, display", else: type}
            aria-pressed={to_string(type == @category)}
          >
            <span class="category">{if type == "SESS/POWER/DISP", do: "System", else: type}</span>
          </button>
        </div>
        <div class="actions">
          <form phx-change="app" id="app-filter">
            <label for="capture-app">App</label>
            <select id="capture-app" name="app">
              <option value="" selected={@app == ""}>All apps</option>
              <option :for={app <- Enum.sort(Map.keys(@stats.apps))} value={app} selected={app == @app}>
                {app}
              </option>
            </select>
          </form>
          <button
            id="reset-filters"
            type="button"
            aria-label="Reset filters"
            aria-disabled={to_string(@category == "ALL" and @app == "")}
            phx-click={if @category != "ALL" or @app != "", do: "reset_filters"}
          >
            Reset
          </button>
          <button id="hide-move" type="button" phx-click="toggle_move" aria-pressed={to_string(@hide_move)}>
            Hide MOVE
          </button>
          <button id="pause" type="button" phx-click="toggle_pause" data-paused={to_string(!is_nil(@paused_rows))}>
            {if is_nil(@paused_rows), do: "Pause", else: "Resume"}
          </button>
          <button id="clear" type="button" phx-click="clear">Clear buffer</button>
        </div>
      </div>

      <div class="panels">
        <section class="panel events-panel" aria-labelledby="events-heading">
          <div class="panel-heading">
            <div class="identity">
              <h2 id="events-heading">Event stream</h2>
              <span :if={@paused_rows} class="feed-state" data-state="paused">Paused</span>
              <span :if={!@paused_rows} class="feed-state" data-state={if @runtime.connected, do: "live", else: "waiting"}>
                {if @runtime.connected, do: "Live", else: "Waiting"}
              </span>
            </div>
            <span class="hint">Latest {@row_limit} matching</span>
          </div>
          <div class="table-wrap" role="region" aria-label="Captured events" tabindex="0">
            <table class="events-table">
              <colgroup>
                <col class="event-time" /><col class="event-seq" /><col class="event-type" />
                <col class="event-app" /><col />
              </colgroup>
              <thead><tr><th scope="col">Time</th><th scope="col" class="numeric">Seq</th><th scope="col">Type</th><th scope="col">App</th><th scope="col">Details</th></tr></thead>
              <tbody id="events" phx-update="stream">
                <tr :for={{id, event} <- @streams.events} id={id} data-type={event.type}>
                  <td
                    id={"#{id}-time"}
                    class="muted"
                    phx-hook="LocalTime"
                    data-utc-ms={event.utc_ms}
                    title={if is_integer(event.utc_ms), do: "UTC"}
                  >
                    {timestamp(event.utc_ms, event.timestamp)}
                  </td>
                  <td class="numeric muted">{event.seq}</td>
                  <td class="category">{event.type}</td>
                  <td title={event.app}>{event.app}</td>
                  <td title={event.detail}>{event.detail}</td>
                </tr>
              </tbody>
              <tbody class="empty-events">
                <tr>
                  <td class="empty" colspan="5">
                    {cond do
                      @category != "ALL" or @app != "" -> "No events match the current filters."
                      @paused_rows -> "The stream is paused. Resume to see incoming events."
                      @runtime.connected -> "Waiting for captured events."
                      true -> "Start the Menu Nook tray to connect capture."
                    end}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <aside class="rail" aria-label="Session breakdown">
        <section class="panel" aria-labelledby="apps-heading">
          <div class="panel-heading">
            <h2 id="apps-heading">Top apps</h2>
            <span class="hint">Session totals</span>
          </div>
          <div class="table-wrap" role="region" aria-label="App summary" tabindex="0">
            <table class="apps-table">
              <colgroup>
                <col /><col class="app-total" /><col class="app-count" span="3" /><col class="app-time" />
              </colgroup>
              <thead>
                <tr>
                  <th scope="col">App</th>
                  <th scope="col" class="numeric">Total</th>
                  <th scope="col" class="numeric" title="Keyboard events">Key</th>
                  <th scope="col" class="numeric" title="Mouse click events">Clk</th>
                  <th scope="col" class="numeric" title="Focus changes">Foc</th>
                  <th scope="col" class="numeric">Last seen</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={{name, app} <- top_apps(@stats.apps)} id={"app-" <> Base.url_encode64(name, padding: false)}>
                  <td>
                    <button
                      class="app-button"
                      type="button"
                      phx-click="app"
                      phx-value-app={if @app == name, do: "", else: name}
                      aria-pressed={to_string(@app == name)}
                      title={name}
                    >
                      {name}
                    </button>
                  </td>
                  <td class="numeric" title={app.total}>{app.total}</td>
                  <td class="numeric" title={Map.get(app.counts, "KEY", 0)}>{Map.get(app.counts, "KEY", 0)}</td>
                  <td class="numeric" title={Map.get(app.counts, "CLICK", 0)}>{Map.get(app.counts, "CLICK", 0)}</td>
                  <td class="numeric" title={Map.get(app.counts, "FOCUS", 0)}>{Map.get(app.counts, "FOCUS", 0)}</td>
                  <td
                    id={"app-time-" <> Base.url_encode64(name, padding: false)}
                    class="numeric muted"
                    phx-hook="LocalTime"
                    data-utc-ms={app.last_seen}
                    data-compact
                    title={if is_integer(app.last_seen), do: "#{timestamp(app.last_seen, app.last_seen_boot)} UTC"}
                  >
                    {timestamp(app.last_seen, app.last_seen_boot, "%H:%M:%S")}
                  </td>
                </tr>
                <tr :if={map_size(@stats.apps) == 0}><td class="empty" colspan="6">No apps captured</td></tr>
              </tbody>
            </table>
          </div>
        </section>
        <section :if={@stats.total > 0} class="panel" aria-labelledby="mix-heading">
          <div class="panel-heading">
            <h2 id="mix-heading">Event mix</h2>
            <span class="hint">Session totals</span>
          </div>
          <dl class="mix">
            <div :for={type <- @event_types} data-type={type}>
              <dt class="category">{type}</dt>
              <dd>
                <meter aria-label={"#{type} share of captured events"} max={@stats.total} value={Map.get(@stats.types, type, 0)} />
                <span>{Map.get(@stats.types, type, 0)}</span>
              </dd>
            </div>
          </dl>
        </section>
        </aside>
      </div>
    </main>
    """
  end
end
