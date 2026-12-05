defmodule NookDesktop.DashboardLive do
  use Phoenix.LiveView, layout: false
  alias NookDesktop.CaptureStore

  @categories ~w(ALL KEY CLICK WHEEL MOVE FOCUS TITLE GEOM SESS/POWER/DISP)
  @system_types ~w(SESS POWER DISP)
  @row_limit 200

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
        categories: @categories,
        category: "ALL",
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

  defp matches?(row, %{app: app, category: category}) do
    (app == "" or row.app == app) and
      (category in ["ALL", row.type] or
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

  defp top_apps(apps) do
    Enum.sort_by(apps, fn {name, app} -> {-app.total, name} end) |> Enum.take(10)
  end

  defp timestamp(utc_ms, boot_ms) when is_integer(utc_ms) do
    case DateTime.from_unix(utc_ms, :millisecond) do
      {:ok, time} -> Calendar.strftime(time, "%Y-%m-%d %H:%M:%S") <> "." <> milliseconds(utc_ms)
      {:error, _} -> timestamp(nil, boot_ms)
    end
  end

  defp timestamp(_, boot_ms) when is_integer(boot_ms),
    do: "Boot + " <> :erlang.float_to_binary(boot_ms / 1_000, decimals: 3) <> " s"

  defp timestamp(_, _), do: "—"

  defp milliseconds(ms),
    do: ms |> Integer.mod(1_000) |> Integer.to_string() |> String.pad_leading(3, "0")

  @impl true
  def render(assigns) do
    ~H"""
    <main>
      <header class="heading">
        <div>
          <h1>Desktop capture</h1>
          <p class="runtime">
            nook_desktop · PID {@runtime.pid} · {@runtime.uptime}s uptime ·
            {@runtime.processes} processes · {:erlang.float_to_binary(@runtime.memory, decimals: 1)} MiB
          </p>
        </div>
        <p id="pipe-status" class="connection" data-connected={to_string(@runtime.connected)}>
          ● Named pipe {if @runtime.connected, do: "connected", else: "disconnected"}
        </p>
      </header>

      <dl class="metrics">
        <div><dt>Events / sec</dt><dd id="event-rate">{:erlang.float_to_binary(@rate, decimals: 1)}</dd></div>
        <div><dt>Total captured</dt><dd id="event-total">{@stats.total}</dd></div>
        <div><dt>Active app</dt><dd id="active-app">{@stats.active_app || "—"}</dd></div>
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
            aria-pressed={to_string(type == @category)}
          >
            {type}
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
          <button id="pause" type="button" phx-click="toggle_pause">
            {if is_nil(@paused_rows), do: "Pause", else: "Resume"}
          </button>
          <button id="clear" type="button" phx-click="clear">Clear buffer</button>
        </div>
      </div>

      <div class="panels">
        <section class="panel" aria-labelledby="events-heading">
          <div class="panel-heading">
            <h2 id="events-heading">Event stream</h2>
            <span class="hint">Latest 200 matching events</span>
          </div>
          <div class="table-wrap" role="region" aria-label="Captured events" tabindex="0">
            <table>
              <thead><tr><th>Captured (UTC)</th><th>Seq</th><th>Type</th><th>App</th><th>Details</th></tr></thead>
              <tbody id="events" phx-update="stream">
                <tr :for={{id, event} <- @streams.events} id={id} data-type={event.type}>
                  <td>{timestamp(event.utc_ms, event.timestamp)}</td>
                  <td>{event.seq}</td>
                  <td class="category">{event.type}</td>
                  <td>{event.app}</td>
                  <td>{event.detail}</td>
                </tr>
              </tbody>
              <tbody class="empty-events"><tr><td class="empty" colspan="5">No matching events</td></tr></tbody>
            </table>
          </div>
        </section>

        <section class="panel" aria-labelledby="apps-heading">
          <div class="panel-heading">
            <h2 id="apps-heading">Top apps</h2>
            <span class="hint">Session totals</span>
          </div>
          <div class="table-wrap" role="region" aria-label="App summary" tabindex="0">
            <table>
              <thead>
                <tr><th>App</th><th>Total</th><th>Keys</th><th>Clicks</th><th>Focus</th><th>Last seen (UTC)</th></tr>
              </thead>
              <tbody>
                <tr :for={{name, app} <- top_apps(@stats.apps)}>
                  <td>{name}</td>
                  <td>{app.total}</td>
                  <td>{Map.get(app.counts, "KEY", 0)}</td>
                  <td>{Map.get(app.counts, "CLICK", 0)}</td>
                  <td>{Map.get(app.counts, "FOCUS", 0)}</td>
                  <td>{timestamp(app.last_seen, app.last_seen_boot)}</td>
                </tr>
                <tr :if={map_size(@stats.apps) == 0}><td class="empty" colspan="6">No apps captured</td></tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </main>
    """
  end
end
