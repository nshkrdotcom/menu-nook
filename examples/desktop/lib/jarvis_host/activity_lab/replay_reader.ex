defmodule NookDesktop.JarvisHost.ActivityLab.ReplayReader do
  @moduledoc "One read-only cursor over committed native replay pages. No journal admission."
  use GenServer
  require Logger
  alias Exqlite.Sqlite3, as: SQL
  alias NookDesktop.JarvisHost, as: H
  alias H.ActivityLab.Session
  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  @packed 88
  @page_limit 256
  @idle 100
  @window_kinds %{
    3 => :focus,
    0x0016 => :window,
    0x0017 => :window,
    0x8000 => :window,
    0x8001 => :window,
    0x8002 => :window,
    0x8003 => :window,
    0x800B => :window,
    0x800C => :window,
    0x8017 => :window,
    0x8018 => :window,
    0x10000 => :baseline_begin,
    0x10001 => :baseline_window,
    0x10002 => :baseline_end,
    0x10003 => :clock,
    0x10004 => :display,
    0x10006 => :baseline_partial,
    0x10007 => :focus,
    0x10008 => :display_begin,
    0x10009 => :display_monitor,
    0x1000A => :display_end
  }
  @select "SELECT p.id,p.recording,p.first_seq,p.last_seq,p.first_mono,p.last_mono,p.utc_us,p.format,p.mouse_count,p.window_count,p.bytes,p.mouse,r.boot,r.epoch,r.frequency,r.end_reason FROM page p JOIN recording r ON r.id=p.recording"

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :read, 0)

    {:ok,
     %{
       config: config,
       db: nil,
       run: nil,
       cursor: nil,
       pending: nil,
       last_seq: nil,
       recording: nil,
       windows: %{},
       baseline: :waiting,
       display_status: :unknown,
       display_pending: [],
       display_rows: [],
       display_complete_count: 0,
       display_partial_count: 0,
       window_state_count: 0,
       high: nil,
       lower: nil,
       read: 0,
       pages: 0,
       gap_count: 0,
       version: nil,
       last_status: nil,
       playback_start: nil,
       end_confirmed: false,
       source_start: nil,
       initial_high: nil,
       baseline_page: nil,
       baseline_seq: nil,
       seeded: false,
       native_progress: %{},
       earliest_us: nil,
       latest_us: nil,
       progress_at: nil,
       reconstructed: 0
     }}
  end

  @impl true
  def handle_info(:read, s) do
    case Session.credit(:replay) do
      {:ok, credit} ->
        s = if s.run != credit.run, do: reset(s, credit.run), else: s
        {next, delay} = step(s, credit)
        Process.send_after(self(), :read, delay)
        {:noreply, next}

      _ ->
        Process.send_after(self(), :read, @idle)
        {:noreply, if(s.run, do: reset(s, nil), else: s)}
    end
  rescue
    _ ->
      Process.send_after(self(), :read, 500)
      {:noreply, report(reset(s, s.run), :reader_failure)}
  catch
    :exit, _ ->
      Process.send_after(self(), :read, 500)
      {:noreply, reset(s, nil)}
  end

  # The synchronous native helper collects exit_status itself. With exits
  # trapped for SQLite cleanup, the normal linked-port EXIT can arrive later.
  # It must not restart the cursor or expose a private state in a crash report.
  def handle_info({:EXIT, port, :normal}, s) when is_port(port), do: {:noreply, s}

  def handle_info(_message, s) do
    Logger.error("Activity Lab replay reader received an unexpected message")
    {:noreply, s}
  end

  defp step(%{db: nil} = s, credit) do
    case open(s.config) do
      {:ok, db, version} -> step(%{s | db: db, version: version}, credit)
      {:error, reason} -> {report(s, reason), 500}
    end
  end

  defp step(%{cursor: nil} = s, credit) do
    case initial_cursor(s.db, credit) do
      {:ok, low, high, start, baseline_seq} ->
        step(
          %{
            s
            | cursor: low - 1,
              lower: low,
              initial_high: high,
              baseline_page: low,
              baseline_seq: baseline_seq,
              high: high,
              playback_start: credit.started_mono,
              source_start: start
          },
          credit
        )

      {:error, reason} ->
        if credit.mode == :playback, do: Session.playback_finished(credit.run, reason)
        {report(refresh_progress(s, credit), reason), 250}
    end
  end

  defp step(%{pending: %{rows: rows}} = s, %{mode: :playback} = credit) do
    elapsed = max(0, System.monotonic_time(:microsecond) - s.playback_start)
    {due, later} = Enum.split_while(rows, &(&1.playback_offset <= elapsed))

    if due == [] do
      delay = min(100, max(1, div(hd(later).playback_offset - elapsed, 1000)))
      {s, delay}
    else
      deliver_due(s, credit, due, later, elapsed)
    end
  end

  defp step(%{end_confirmed: true} = s, %{mode: :playback} = credit) do
    elapsed = max(0, System.monotonic_time(:microsecond) - s.playback_start)

    if elapsed >= credit.to_us - credit.from_us do
      finish_playback(s, credit, :playback_complete)
    else
      {report(s, :playback_waiting_end), @idle}
    end
  end

  defp step(s, credit) do
    s = refresh_progress(s, credit)

    case next_page(s.db, s.cursor, credit, s.initial_high) do
      {:ok, page} ->
        accept_page(s, credit, page)

      :empty ->
        if credit.mode == :live do
          {report(s, live_status(s, :caught_up)), @idle}
        else
          # Exhaustion of the frozen cursor is not evidence that the selected
          # range was covered. In particular, a crash tail may be unknown.
          finish_playback(s, credit, :range_unavailable)
        end

      {:error, reason} ->
        if credit.mode == :playback, do: Session.playback_finished(credit.run, reason)
        {report(s, reason), 250}
    end
  end

  defp accept_page(s, credit, page) do
    cond do
      missing_page?(s, page) ->
        missing_coverage(s, credit, page)

      playback_boundary?(s, credit, page) ->
        Session.playback_finished(credit.run, :clock_or_recording_boundary)
        {report(s, :clock_or_recording_boundary), @idle}

      true ->
        accept_contiguous_page(s, credit, page)
    end
  end

  # A live run begins at the latest complete baseline and high-water mark.
  # Earlier pages reconstruct context only, not a backlog of old model calls.
  defp deliver_page(s, %{mode: :live} = credit, page, _rows) when page.id <= s.initial_high do
    next = %{s | cursor: page.id}

    if page.id == s.initial_high do
      context = if next.baseline == :complete, do: baseline_rows(next), else: []

      case publish(next, credit, context, live_status(next, :baseline_ready), 0) do
        {:ok, n} -> {%{n | seeded: n.baseline == :complete}, 0}
        :stale -> {reset(s, nil), @idle}
      end
    else
      {report(next, :reconstructing), 0}
    end
  end

  defp deliver_page(s, %{mode: :live} = credit, page, rows) do
    case publish(s, credit, rows, live_status(s, :reading), 0) do
      {:ok, next} -> {%{next | cursor: page.id}, 0}
      :stale -> {reset(s, nil), @idle}
    end
  end

  defp deliver_page(s, %{mode: :playback} = credit, page, rows) do
    rows =
      if page.id == s.baseline_page,
        do: Enum.drop_while(rows, &(&1.seq < s.baseline_seq)),
        else: rows

    case playback_slice(rows, credit.from_us, credit.to_us) do
      {:error, reason} ->
        finish_playback(s, credit, reason)

      {before, selected, terminal} ->
        next = Enum.reduce(before, s, &apply_window/2)
        plan_playback(next, credit, page, selected, terminal)
    end
  end

  # Preserve sequence order. A gap can start before the selected range and
  # still intersect it. A clock marker cannot prove coverage by its new UTC.
  @doc false
  def playback_slice(rows, from, to) do
    {before, remaining} = Enum.split_while(rows, &before_range?(&1, from))

    case Enum.find(before, &reconstruction_boundary?/1) do
      %{kind: :clock} -> {:error, :clock_or_recording_boundary}
      %{kind: :gap} -> {:error, :coverage_gap}
      nil -> slice_selected(before, remaining, to)
    end
  end

  defp before_range?(%{kind: :gap, last_us: last}, from), do: last < from
  defp before_range?(row, from), do: row.utc_us < from

  defp reconstruction_boundary?(%{kind: :clock}), do: true
  defp reconstruction_boundary?(%{kind: :gap, reason: reason}), do: reason != "excluded_context"
  defp reconstruction_boundary?(_), do: false

  defp slice_selected(before, remaining, to) do
    {selected, tail} =
      Enum.split_while(remaining, &(&1.utc_us < to and not reconstruction_boundary?(&1)))

    case tail do
      [] -> {before, selected, nil}
      [%{kind: :clock} | _] -> {before, selected, :clock_or_recording_boundary}
      [%{utc_us: utc} | _] when utc >= to -> {before, selected, :playback_complete}
      [%{kind: :gap} = gap | _] -> {before, selected ++ [gap], :coverage_gap}
    end
  end

  # A quiet covered range still has a starting state. The end witness is
  # not itself emitted into the requested range.
  defp plan_playback(%{seeded: false, baseline: :complete} = s, credit, page, [], :playback_complete) do
    with {:ok, s} <- start_playback(s, credit),
         {:ok, next} <- publish(s, credit, baseline_rows(s), :baseline_ready, 0) do
      finish_page(%{next | seeded: true}, credit, page.id, :playback_complete)
    else
      _ -> {reset(s, nil), @idle}
    end
  end

  defp plan_playback(s, credit, page, [], terminal),
    do: finish_page(s, credit, page.id, terminal)

  defp plan_playback(%{seeded: false, baseline: baseline} = s, credit, _page, _, _)
       when baseline != :complete,
       do: finish_playback(s, credit, :range_unavailable)

  defp plan_playback(s, credit, page, selected, terminal) do
    case start_playback(s, credit) do
      {:ok, started} -> schedule_playback(started, credit, page, selected, terminal)
      _ -> {reset(s, nil), @idle}
    end
  end

  defp start_playback(%{playback_start: start} = s, _) when is_integer(start), do: {:ok, s}

  defp start_playback(s, credit) do
    case Session.playback_ready(credit.run) do
      {:ok, start} -> {:ok, %{s | playback_start: start}}
      error -> error
    end
  end

  defp schedule_playback(s, credit, page, selected, terminal) do
    # Exclusion markers contain UTC bounds but only a page-level monotonic
    # value. Do not use that placeholder to establish the source clock.
    first = Enum.find(selected, &(&1.kind != :gap))
    anchor =
      (if s.seeded, do: s.source_start) ||
        if(first, do: first.mono_us - (first.utc_us - credit.from_us))

    context = if s.seeded, do: [], else: baseline_rows(s)

    timed =
      Enum.map(context, &Map.merge(&1, %{playback_offset: 0, seed_context: true})) ++
        Enum.map(selected, fn row ->
          offset =
            if row.kind == :gap or is_nil(anchor),
              do: row.utc_us - credit.from_us,
              else: row.mono_us - anchor

          Map.put(row, :playback_offset, max(0, offset))
        end)

    # Scheduled rows are not yet observed in the playback view. Apply them
    # only when their source offsets become due.
    step(
      %{
        s
        | pending: %{id: page.id, rows: timed, terminal: terminal},
          seeded: true,
          source_start: anchor
      },
      credit
    )
  end

  defp finish_page(s, _credit, id, nil), do: {%{s | cursor: id, pending: nil}, 0}

  defp finish_page(%{baseline: baseline, seeded: seeded} = s, credit, id, :playback_complete)
       when baseline == :complete or seeded do
    step(%{s | cursor: id, pending: nil, end_confirmed: true}, credit)
  end

  defp finish_page(s, credit, _id, :playback_complete),
    do: finish_playback(s, credit, :range_unavailable)

  defp finish_page(s, credit, _id, terminal), do: finish_playback(s, credit, terminal)

  defp finish_playback(s, credit, reason) do
    Session.playback_finished(credit.run, reason)
    {report(s, reason), @idle}
  end

  defp publish(s, credit, rows, status, drift) do
    s = report(s, status, drift)

    case Session.ingest(credit.run, :replay, rows, health(s, status, drift)) do
      :ok -> {:ok, s}
      _ -> :stale
    end
  end

  defp clear_display(s, status \\ :unknown),
    do: %{s | display_status: status, display_pending: [], display_rows: []}

  defp apply_window(%{kind: :baseline_begin}, s),
    do: clear_display(%{s | windows: %{}, baseline: :building})

  defp apply_window(%{kind: :baseline_end}, %{baseline: :building} = s),
    do: %{s | baseline: :complete}

  defp apply_window(%{kind: :baseline_end}, s), do: s
  defp apply_window(%{kind: :gap, reason: "excluded_context"}, s) do
    # Known exclusions still prevent calling a partially received display
    # enumeration complete. A previous complete layout is last-observed only.
    status = if s.display_rows == [], do: :unknown, else: :last_observed
    %{s | display_status: status, display_pending: []}
  end

  defp apply_window(%{kind: :baseline_partial}, s),
    do: clear_display(%{s | baseline: :partial, windows: %{}})

  defp apply_window(%{kind: kind}, s) when kind in [:gap, :clock],
    do: clear_display(%{s | baseline: :partial, windows: %{}})

  defp apply_window(%{kind: :display}, s), do: clear_display(s)

  defp apply_window(%{kind: :display_begin} = row, s),
    do: %{clear_display(s, :building) | display_pending: [row]}

  defp apply_window(%{kind: :display_monitor} = row, %{display_status: :building} = s) do
    if length(s.display_pending) <= 32 and display_monitor?(row) and
         next_display_row?(s.display_pending, row),
      do: %{s | display_pending: [row | s.display_pending]},
      else: clear_display(s, :partial)
  end

  defp apply_window(%{kind: :display_end} = row, s) do
    monitors = Enum.filter(s.display_pending, &(&1.kind == :display_monitor))

    if s.display_status == :building and row.status == "complete" and
         length(monitors) in 1..32 and row.geometry == [length(monitors), nil, nil, nil] and
         next_display_row?(s.display_pending, row) and
         Enum.count(monitors, &(&1.status == "primary")) == 1 do
      %{s | display_status: :complete, display_rows: Enum.reverse([row | s.display_pending]),
        display_pending: [], display_complete_count: s.display_complete_count + 1}
    else
      %{clear_display(s, :partial) | display_partial_count: s.display_partial_count + 1}
    end
  end

  defp apply_window(%{kind: :window, event: 0x8001, subject: id}, s),
    do: %{s | windows: Map.delete(s.windows, id)}

  defp apply_window(%{kind: kind, subject: id} = row, s)
       when kind in [:focus, :window, :baseline_window] and is_integer(id) do
    # Bound metadata separately from the page. Oversized old windows are not
    # quietly associated with a later mouse event.
    windows = Map.put(s.windows, id, row)

    windows =
      if map_size(windows) > 4096 or :erlang.external_size(windows) > 1_048_576,
        do: windows |> Enum.sort_by(fn {_, v} -> -v.seq end) |> Enum.take(64) |> Map.new(),
        else: windows

    count = s.window_state_count + if(Map.has_key?(row, :visibility), do: 1, else: 0)
    %{s | windows: windows, window_state_count: count}
  end

  defp apply_window(_, s), do: s

  defp next_display_row?([prev | _], row),
    do: prev.recording == row.recording and prev.seq + 1 == row.seq

  defp next_display_row?(_, _), do: false

  defp display_monitor?(%{geometry: [x, y, w, h], monitor: [mx, my, mw, mh], dpi: dpi, status: status}) do
    Enum.all?([x, y, w, h, mx, my, mw, mh], &is_integer/1) and w > 0 and h > 0 and
      mw >= 0 and mh >= 0 and (is_nil(dpi) or (is_integer(dpi) and dpi > 0)) and
      status in ["primary", "secondary"]
  end

  defp display_monitor?(_), do: false

  defp baseline_rows(s) do
    # Seed only complete last-observed groups, never an unfinished enumeration.
    (Map.values(s.windows) ++ s.display_rows) |> Enum.sort_by(& &1.seq)
  end

  defp display_layout(s) do
    for row <- s.display_rows, row.kind == :display_monitor do
      Map.take(row, [:geometry, :monitor, :dpi, :status, :observed_us])
    end
  end

  defp live_status(%{baseline: :complete}, status), do: status
  defp live_status(_, _), do: :waiting_baseline

  # Progress is informational, not the source of the next page decision. Do
  # not rescan the whole recording for min/max and writer metrics per page.
  defp refresh_progress(s, credit) do
    now = System.monotonic_time(:millisecond)

    if is_nil(s.progress_at) or now - s.progress_at >= 1_000 do
      case snapshot(s.db, fn -> progress(s.db, credit, s.initial_high) end) do
        {:ok, p} ->
          %{
            s
            | high: p.high,
              lower: p.lower,
              native_progress: p.native,
              earliest_us: p.earliest_us,
              latest_us: p.latest_us,
              progress_at: now
          }

        _ -> s
      end
    else
      s
    end
  end

  defp health(s, status, drift) do
    %{
      status: status,
      run: s.run,
      earliest_us: s.earliest_us,
      latest_us: s.latest_us,
      cursor: s.cursor,
      high: s.high,
      lower: s.lower,
      recording: s.recording,
      last_seq: s.last_seq,
      read: s.read,
      pages: s.pages,
      gaps: s.gap_count,
      baseline: s.baseline,
      display_status: s.display_status,
      display_monitor_count: length(display_layout(s)),
      display_complete_count: s.display_complete_count,
      display_partial_count: s.display_partial_count,
      window_state_count: s.window_state_count,
      # Private Session view only. DesktopTrace allowlists scalar counts.
      display_layout: display_layout(s),
      baseline_page: s.baseline_page,
      sqlite_version: s.version,
      drift_us: drift,
      reconstructed: s.reconstructed,
      native_version: s.native_progress[:sqlite_version],
      writer_page: s.native_progress[:page],
      writer_seq: s.native_progress[:seq],
      writer_sample_us: s.native_progress[:sample_us],
      commit_us: s.native_progress[:commit_us],
      db_bytes: s.native_progress[:db_bytes],
      free_bytes: s.native_progress[:free_bytes],
      wal_frames: s.native_progress[:wal_frames],
      checkpointed: s.native_progress[:checkpointed],
      freelist_bytes: s.native_progress[:freelist_bytes],
      commit_lt10: s.native_progress[:commit_lt10],
      commit_lt50: s.native_progress[:commit_lt50],
      commit_lt100: s.native_progress[:commit_lt100],
      commit_ge100: s.native_progress[:commit_ge100],
      sqlite_code: s.native_progress[:sqlite_code],
      writer_committed: s.native_progress[:committed],
      writer_excluded: s.native_progress[:excluded],
      writer_lost: s.native_progress[:lost],
      sampled_at_ms: System.system_time(:millisecond)
    }
  end

  defp report(s, status, drift \\ 0) do
    H.DesktopTrace.lab_sample(:reader, health(s, status, drift))

    if status != s.last_status do
      H.Trace.emit(:activity_lab, %{
        component: :replay_reader,
        stage: :read,
        status: status,
        run: s.run,
        recording: s.recording,
        first_page: s.lower,
        last_page: s.cursor,
        end_seq: s.last_seq,
        count: s.read,
        gap_count: s.gap_count
      })
    end

    %{s | last_status: status}
  end

  defp reset(s, run) do
    s = close(s)

    %{
      s
      | run: run,
        cursor: nil,
        pending: nil,
        last_seq: nil,
        recording: nil,
        windows: %{},
        baseline: :waiting,
        display_status: :unknown,
        display_pending: [],
        display_rows: [],
        display_complete_count: 0,
        display_partial_count: 0,
        window_state_count: 0,
        high: nil,
        lower: nil,
        read: 0,
        pages: 0,
        gap_count: 0,
        version: nil,
        last_status: nil,
        playback_start: nil,
        end_confirmed: false,
        source_start: nil,
        initial_high: nil,
        baseline_page: nil,
        baseline_seq: nil,
        seeded: false,
        native_progress: %{},
        earliest_us: nil,
        latest_us: nil,
        progress_at: nil,
        reconstructed: 0
    }
  end

  defp close(%{db: nil} = s), do: s

  defp close(s) do
    _ = SQL.close(s.db)
    %{s | db: nil, cursor: nil, pending: nil}
  end

  @impl true
  def terminate(_, s) do
    close(s)
    :ok
  end

  defp open(config) do
    path = Path.join(config.dir <> ".replay", "replay.sqlite3")

    with {:ok, identity} when byte_size(identity) == 64 <-
           H.Process.run(
             config.helper,
             ["--jarvis-replay-check", config.dir],
             timeout: 1500
           ),
         {:ok, %{type: :regular, links: 1}} <- File.lstat(path),
         {:ok, db} <- SQL.open(path, mode: :readonly) do
      result =
        with :ok <- SQL.execute(db, "PRAGMA query_only=ON;PRAGMA busy_timeout=250"),
             {:ok, [[^identity, 1]]} <- query(db, "SELECT profile,format FROM identity", []),
             {:ok, [[version]]} <- query(db, "SELECT sqlite_version()", []),
             do: {:ok, db, version}

      case result do
        {:ok, _, _} ->
          result

        _ ->
          SQL.close(db)
          {:error, :identity_or_schema}
      end
    else
      _ -> {:error, :replay_unavailable}
    end
  end

  defp initial_cursor(db, %{mode: :live, binding: {boot, epoch}}) do
    snapshot(db, fn ->
      with {:ok, [[recording, high]]} when is_integer(high) <-
             query(
               db,
               "SELECT r.id,(SELECT id FROM page WHERE recording=r.id ORDER BY first_seq DESC LIMIT 1) AS high FROM recording r WHERE r.boot=? AND r.epoch=? AND high IS NOT NULL ORDER BY high DESC LIMIT 1",
               [boot, epoch]
             ) do
        case complete_baseline(db, recording, high, nil) do
          {:ok, low, seq} -> {:ok, low, high, nil, seq}
          {:error, :no_baseline} ->
            # New/partial recording: continue reading the committed tail
            # without inventing a starting window map. A later complete
            # enumeration repairs it; a missing baseline cannot blind live UI.
            {:ok, high + 1, high, nil, nil}
          error -> error
        end
      else
        _ -> {:error, :waiting_baseline}
      end
    end)
  end

  defp initial_cursor(db, %{mode: :playback} = credit), do: playback_cursor(db, credit)

  # Restrict the indexed baseline/end/interrupt searches to this recording's
  # page range. A gap overlapping either boundary also invalidates the seed.
  defp complete_baseline(db, recording, high, before) do
    sql = """
    SELECT b.page,b.seq
    FROM window_event b JOIN page p ON p.id=b.page
    WHERE b.kind=65536 AND p.recording=?1 AND b.page<=?2
      AND b.page>=(SELECT id FROM page WHERE recording=?1 ORDER BY first_seq LIMIT 1)
      AND (?3 IS NULL OR b.utc_us<=?3)
      AND EXISTS(
        SELECT 1 FROM window_event e JOIN page ep ON ep.id=e.page
        WHERE e.kind=65538 AND ep.recording=p.recording
          AND e.page BETWEEN b.page AND ?2 AND e.seq>b.seq
          AND (?3 IS NULL OR e.utc_us<=?3)
          AND NOT EXISTS(
            SELECT 1 FROM window_event x JOIN page xp ON xp.id=x.page
            WHERE xp.recording=p.recording AND x.kind IN (65536,65539,65542)
              AND x.page BETWEEN b.page AND e.page AND x.seq>b.seq AND x.seq<e.seq)
          AND NOT EXISTS(
            SELECT 1 FROM gap g JOIN page gp ON gp.id=g.page
            WHERE gp.recording=p.recording AND g.page BETWEEN b.page AND e.page
              AND g.last_seq>=b.seq AND g.first_seq<=e.seq AND g.reason<>'excluded_context'))
    ORDER BY b.page DESC,b.seq DESC LIMIT 1
    """

    case query(db, sql, [recording, high, before]) do
      {:ok, [[page, seq]]} -> {:ok, page, seq}
      {:ok, []} -> {:error, :no_baseline}
      _ -> {:error, :sqlite_read_failed}
    end
  end

  @doc false
  def playback_cursor(db, %{from_us: from}) do
    snapshot(db, fn ->
      with {:ok, [[recording]]} <-
             query(
               db,
               "SELECT recording FROM page WHERE utc_us<=? ORDER BY utc_us DESC,id DESC LIMIT 1",
               [from]
             ),
           {:ok, [[high]]} when is_integer(high) <-
             query(db, "SELECT max(id) FROM page", []),
           {:ok, low, seq} <- complete_baseline(db, recording, high, from) do
        {:ok, low, high, from, seq}
      else
        _ -> {:error, :range_unavailable}
      end
    end)
  end

  defp next_page(db, cursor, credit, upper) do
    snapshot(db, fn -> read_page(db, cursor, credit, upper) end)
  end

  defp decode_page(db, [
         id,
         recording,
         first,
         last,
         mono,
         last_mono,
         utc,
         1,
         mice,
         windows,
         bytes,
         payload,
         boot,
         epoch,
         frequency,
         end_reason
       ])
       when is_integer(id) and is_binary(recording) and mice in 0..@page_limit and
              windows in 0..@page_limit and mice + windows <= @page_limit and is_binary(payload) and
              byte_size(payload) == bytes and bytes == mice * @packed do
    with {:ok, mouse} <- decode_mouse(payload, recording, id),
         {:ok, deltas} <-
           query(
             db,
             "SELECT seq,kind,mono_us,utc_us,event_time,incarnation,foreground,title,app,x,y,w,h,mx,my,mw,mh,dpi,status,observed_us FROM window_event WHERE page=? ORDER BY seq",
             [id]
           ),
         true <- length(deltas) == windows,
         {:ok, gaps} <-
           query(
             db,
             "SELECT first_seq,last_seq,first_us,last_us,known_count,reason FROM gap WHERE page=?",
             [id]
           ),
         {:ok, rows} <- decode_rows(recording, id, mono, mouse, deltas, gaps),
         true <- contiguous?(rows, first, last),
         true <- Enum.all?(rows, &(&1.mono_us >= mono and &1.mono_us <= last_mono)) do
      {:ok,
       %{
         id: id,
         recording: recording,
         first_seq: first,
         last_seq: last,
         first_mono: mono,
         last_mono: last_mono,
         utc: utc,
         mouse_count: mice,
         window_count: windows,
         rows:
           Enum.map(
             rows,
             &Map.merge(&1, %{
               boot: boot,
               epoch: epoch,
               frequency: frequency,
               end_reason: end_reason
             })
           )
       }}
    else
      _ -> {:error, :decode_failed}
    end
  end

  defp decode_page(_, _), do: {:error, :unknown_format}

  @doc false
  def decode_mouse(payload, recording, page)
      when is_binary(payload) and rem(byte_size(payload), @packed) == 0 do
    rows =
      for <<seq::little-unsigned-64, mono::little-unsigned-64, utc::little-unsigned-64,
            device::little-unsigned-64, foreground::little-unsigned-64,
            pointer::little-unsigned-64, flags::little-unsigned-16, buttons::little-unsigned-16,
            wheel::little-signed-16, valid::little-unsigned-16, dx::little-signed-32,
            dy::little-signed-32, x::little-signed-32, y::little-signed-32,
            raw_buttons::little-unsigned-32, extra::little-unsigned-32,
            event_time::little-unsigned-32, reserved::little-unsigned-32 <- payload>> do
        %{
          origin: :measured,
          recording: recording,
          page: page,
          seq: seq,
          last_seq: seq,
          mono_us: mono,
          utc_us: utc,
          kind: :mouse,
          subject: if(foreground == 0, do: nil, else: foreground),
          device: device,
          foreground: foreground,
          pointer: pointer,
          flags: flags,
          buttons: buttons,
          wheel: wheel,
          valid: valid,
          dx: dx,
          dy: dy,
          x: x,
          y: y,
          raw_buttons: raw_buttons,
          extra: extra,
          event_time: event_time,
          reserved: reserved
        }
      end

    if Enum.all?(rows, &(&1.seq > 0 and &1.reserved == 0 and &1.valid in 0..1)),
      do: {:ok, rows},
      else: {:error, :decode_failed}
  end

  def decode_mouse(_, _, _), do: {:error, :decode_failed}

  defp decode_rows(recording, id, mono, mouse, deltas, gaps) do
    windows =
      Enum.map(deltas, fn [
                            seq,
                            event,
                            m,
                            u,
                            event_time,
                            subject,
                            foreground,
                            title,
                            app,
                            x,
                            y,
                            w,
                            h,
                            mx,
                            my,
                            mw,
                            mh,
                            dpi,
                            status,
                            observed
                          ] ->
        %{
          origin: :measured,
          recording: recording,
          page: id,
          seq: seq,
          last_seq: seq,
          mono_us: m,
          utc_us: u,
          event_time: event_time,
          event: event,
          kind: Map.fetch!(@window_kinds, event),
          subject: subject,
          foreground: foreground,
          title: checked_text(title, 65_536),
          app: checked_text(app, 65_536),
          geometry: [x, y, w, h],
          monitor: [mx, my, mw, mh],
          dpi: dpi,
          status: status,
          observed_us: observed
        }
        |> decode_window_state()
      end)

    gap_rows =
      Enum.map(gaps, fn [first, last, utc, final, count, reason] ->
        %{
          origin: :measured,
          recording: recording,
          page: id,
          seq: first,
          last_seq: last,
          mono_us: mono,
          utc_us: utc,
          last_us: final,
          count: count,
          kind: :gap,
          reason: reason
        }
      end)

    {:ok, Enum.sort_by(mouse ++ windows ++ gap_rows, & &1.seq)}
  rescue
    _ -> {:error, :decode_failed}
  end

  # Format 1's status remains a controlled text observation. Earlier rows
  # without observed state have unknown state, never inferred historical state.
  defp decode_window_state(%{status: status} = row) when is_binary(status) do
    case String.split(status, ";", parts: 4) do
      [lookup, "visible=" <> visible, "placement=" <> placement, "cloak=" <> cloak]
      when visible in ["0", "1"] and placement in ["normal", "minimized", "maximized", "unknown"] ->
        case Integer.parse(cloak) do
          {value, ""} when value in -1..7 ->
            Map.merge(row, %{
              status: lookup,
              visibility: if(visible == "1", do: :visible_style, else: :hidden_style),
              placement: placement,
              cloak: if(value < 0, do: nil, else: value)
            })

          _ -> raise ArgumentError
        end

      [_] -> row
      _ -> raise ArgumentError
    end
  end

  defp decode_window_state(row), do: row

  defp checked_text(nil, _), do: nil

  defp checked_text(text, max) when is_binary(text) and byte_size(text) <= max do
    if String.valid?(text), do: text, else: raise(ArgumentError)
  end

  defp contiguous?(rows, first, last) do
    Enum.reduce_while(rows, first, fn row, expected ->
      if row.seq == expected and is_integer(row.last_seq) and row.last_seq >= expected,
        do: {:cont, row.last_seq + 1},
        else: {:halt, :error}
    end) == last + 1
  end

  defp query(db, text, args) do
    with {:ok, stmt} <- SQL.prepare(db, text) do
      try do
        with :ok <- SQL.bind(stmt, args), do: SQL.fetch_all(db, stmt)
      after
        SQL.release(db, stmt)
      end
    end
  end

  defp snapshot(db, fun) do
    case SQL.execute(db, "BEGIN") do
      :ok ->
        try do
          fun.()
        after
          _ = SQL.execute(db, "ROLLBACK")
        end

      _ ->
        {:error, :sqlite_busy}
    end
  end

  defp deliver_due(s, credit, due, later, elapsed) do
    # Context was already reconstructed from the prefix. Do not count or
    # replay it as new native state, and do not advance state ahead of time.
    next_state = Enum.reduce(due, s, fn row, acc ->
      if row[:seed_context], do: acc, else: apply_window(row, acc)
    end)
    due = Enum.map(due, &Map.delete(&1, :seed_context))
    case publish(next_state, credit, due, :playback, max(0, elapsed - List.last(due).playback_offset)) do
      {:ok, next} -> advance_pending(next, credit, s.pending, later)
      :stale -> {reset(s, nil), @idle}
    end
  end

  defp advance_pending(s, credit, pending, []) do
    finish_page(s, credit, pending.id, pending.terminal)
  end

  defp advance_pending(s, _credit, pending, later),
    do: {%{s | pending: %{pending | rows: later}}, 0}

  # The initial cursor is anchored to the chosen complete baseline, which
  # can be much newer than the oldest retained page. Retention's lower
  # frontier is informational and must not be used as the expected page.
  @doc false
  def missing_page?(%{last_seq: nil, cursor: cursor}, page), do: page.id != cursor + 1

  def missing_page?(s, page),
    do: s.recording == page.recording and page.first_seq != s.last_seq + 1

  defp playback_boundary?(s, credit, page),
    do: credit.mode == :playback and not is_nil(s.recording) and s.recording != page.recording

  defp missing_coverage(s, credit, page) do
    coverage = %{
      origin: :measured,
      recording: page.recording,
      page: page.id,
      seq: if(s.last_seq, do: s.last_seq + 1, else: page.first_seq),
      last_seq: max((s.last_seq || page.first_seq - 1) + 1, page.first_seq - 1),
      utc_us: page.utc,
      mono_us: page.first_mono,
      kind: :gap,
      reason: :expired_or_missing
    }

    deliver_missing(s, credit, coverage)
  end

  defp deliver_missing(s, %{mode: :playback} = credit, coverage) do
    _ = publish(s, credit, [coverage], :expired_or_missing, 0)
    Session.playback_finished(credit.run, :expired_or_missing)
    {report(s, :expired_or_missing), @idle}
  end

  defp deliver_missing(s, credit, coverage) do
    case publish(
           clear_display(%{s | windows: %{}, baseline: :partial}),
           credit,
           [coverage],
           :expired_or_missing,
           0
         ) do
      {:ok, next} -> {%{next | cursor: nil, last_seq: nil, recording: nil, seeded: false}, @idle}
      :stale -> {reset(s, nil), @idle}
    end
  end

  defp accept_contiguous_page(s, credit, page) do
    rows = page.rows
    s = if s.recording != page.recording, do: clear_display(%{s | windows: %{}, baseline: :waiting}), else: s

    reconstruction =
      if page.id == s.baseline_page and is_integer(s.baseline_seq),
        do: Enum.drop_while(rows, &(&1.seq < s.baseline_seq)),
        else: rows

    next = if credit.mode == :playback, do: s, else: Enum.reduce(reconstruction, s, &apply_window/2)

    next = %{
      next
      | recording: page.recording,
        last_seq: page.last_seq,
        pages: next.pages + 1,
        read: next.read + Enum.count(rows, &acquired_row?/1),
        reconstructed:
          next.reconstructed +
            Enum.count(
              rows,
              &(&1.kind in [:baseline_window, :baseline_begin, :baseline_end, :baseline_partial])
            ),
        gap_count: next.gap_count + Enum.count(rows, &(&1.kind == :gap))
    }

    deliver_page(next, credit, page, rows)
  end

  defp acquired_row?(row),
    do: row.kind in [:mouse, :display] or (row.kind in [:focus, :window] and row[:event] < 65_536)

  defp page_filter(%{mode: :live, binding: {boot, epoch}}, _),
    do: {"r.boot=? AND r.epoch=?", [boot, epoch]}

  defp page_filter(%{mode: :playback}, upper), do: {"p.id<=?", [upper]}

  defp read_page(db, cursor, credit, upper) do
    {condition, args} = page_filter(credit, upper)

    case query(
           db,
           @select <> " WHERE " <> condition <> " AND p.id>? ORDER BY p.id LIMIT 1",
           args ++ [cursor]
         ) do
      {:ok, []} -> :empty
      {:ok, [row]} -> decode_page(db, row)
      _ -> {:error, :sqlite_read_failed}
    end
  end

  defp progress(db, credit, upper) do
    with {:ok, [[lower, high]]} <- cursor_bounds(db, credit, upper),
         {:ok, [[earliest, latest]]} <- query(db, "SELECT (SELECT utc_us FROM page ORDER BY utc_us LIMIT 1),(SELECT utc_us FROM page ORDER BY utc_us DESC LIMIT 1)", []) do
      {:ok,
       %{
         lower: lower,
         high: high,
         native: native_progress(db),
         earliest_us: earliest,
         latest_us: latest
       }}
    end
  end

  defp cursor_bounds(db, %{mode: :live, binding: {boot, epoch}}, _) do
    query(
      db,
      "SELECT min((SELECT id FROM page WHERE recording=r.id ORDER BY first_seq LIMIT 1)),max((SELECT id FROM page WHERE recording=r.id ORDER BY first_seq DESC LIMIT 1)) FROM recording r WHERE r.boot=? AND r.epoch=?",
      [boot, epoch]
    )
  end

  defp cursor_bounds(db, %{mode: :playback}, upper),
    do: query(db, "SELECT (SELECT id FROM page ORDER BY id LIMIT 1),(SELECT id FROM page WHERE id<=? ORDER BY id DESC LIMIT 1)", [upper])

  defp native_progress(db) do
    case query(
           db,
           "SELECT page,seq,committed,excluded,lost,queue_bytes,sample_us,commit_us,db_bytes,free_bytes,wal_frames,checkpointed,sqlite_version,freelist_bytes,commit_lt10,commit_lt50,commit_lt100,commit_ge100,sqlite_code FROM progress ORDER BY page DESC LIMIT 1",
           []
         ) do
      {:ok, [v]} ->
        Map.new(
          Enum.zip(
            [
              :page,
              :seq,
              :committed,
              :excluded,
              :lost,
              :queue_bytes,
              :sample_us,
              :commit_us,
              :db_bytes,
              :free_bytes,
              :wal_frames,
              :checkpointed,
              :sqlite_version,
              :freelist_bytes,
              :commit_lt10,
              :commit_lt50,
              :commit_lt100,
              :commit_ge100,
              :sqlite_code
            ],
            v
          )
        )

      _ ->
        %{}
    end
  end

end
