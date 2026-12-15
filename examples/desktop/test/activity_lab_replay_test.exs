if Mix.target() == :host do
  defmodule NookDesktop.ActivityLabReplayTest do
    use ExUnit.Case, async: false
    alias Exqlite.Sqlite3, as: SQL
    alias NookDesktop.JarvisHost.ActivityLab.{ReplayReader, Session}

    # Exercise the actual reader, SQLite selection, decoder and scheduler with
    # a controlled receiver. No native capture, model, browser or owner store.
    defmodule Receiver do
      use GenServer
      alias NookDesktop.JarvisHost.ActivityLab.Session

      def start_link(args), do: GenServer.start_link(__MODULE__, args, name: Session)
      @impl true
      def init(args), do: {:ok, args}

      @impl true
      def handle_call({:credit, :replay}, _, {credit, _} = state),
        do: {:reply, {:ok, credit}, state}

      def handle_call({:ingest, run, :replay, rows, _}, _, {_, owner} = state) do
        send(owner, {:ingested, run, rows})
        {:reply, :ok, state}
      end

      def handle_call(:barrier, _, state), do: {:reply, :ok, state}

      @impl true
      def handle_cast({:playback_finished, _, run, reason}, {_, owner} = state) do
        send(owner, {:finished, run, reason})
        {:noreply, state}
      end
    end

    setup do
      {:ok, db} = SQL.open(":memory:")
      on_exit(fn -> SQL.close(db) end)

      :ok =
        SQL.execute(db, """
        CREATE TABLE recording(id TEXT PRIMARY KEY,boot TEXT,epoch INTEGER,frequency INTEGER,end_reason TEXT);
        CREATE TABLE page(id INTEGER PRIMARY KEY,recording TEXT,first_seq INTEGER,last_seq INTEGER,first_mono INTEGER,last_mono INTEGER,utc_us INTEGER,format INTEGER,mouse_count INTEGER,window_count INTEGER,bytes INTEGER,mouse BLOB);
        CREATE TABLE window_event(page INTEGER,seq INTEGER,kind INTEGER,mono_us INTEGER,utc_us INTEGER,event_time INTEGER,incarnation INTEGER,foreground INTEGER,title TEXT,app TEXT,x INTEGER,y INTEGER,w INTEGER,h INTEGER,mx INTEGER,my INTEGER,mw INTEGER,mh INTEGER,dpi INTEGER,status TEXT,observed_us INTEGER);
        CREATE TABLE gap(page INTEGER,first_seq INTEGER,last_seq INTEGER,first_us INTEGER,last_us INTEGER,known_count INTEGER,reason TEXT);
        CREATE TABLE progress(recording TEXT,page INTEGER,seq INTEGER,committed INTEGER,excluded INTEGER,lost INTEGER,queue_bytes INTEGER,sample_us INTEGER,commit_us INTEGER,db_bytes INTEGER,free_bytes INTEGER,wal_frames INTEGER,checkpointed INTEGER,sqlite_version TEXT,freelist_bytes INTEGER,commit_lt10 INTEGER,commit_lt50 INTEGER,commit_lt100 INTEGER,commit_ge100 INTEGER,sqlite_code INTEGER);
        INSERT INTO recording VALUES('r','boot',1,1000000,'unknown_crash_tail');
        """)

      # A clock marker shares the page with the chosen baseline. Starting
      # reconstruction at the exact baseline sequence must ignore that marker.
      page(db, 1, [{1, 5, 65_539}, {2, 10, 65_536}, {3, 11, 65_537}, {4, 12, 65_538}])
      page(db, 2, [{5, 20_000_100, 32_779}])
      {:ok, db: db}
    end

    defp page(db, id, rows) do
      {first, start, _} = hd(rows)
      {last, stop, _} = List.last(rows)

      :ok =
        SQL.execute(
          db,
          "INSERT INTO page VALUES(#{id},'r',#{first},#{last},#{start},#{stop},#{start},1,0,#{length(rows)},0,X'')"
        )

      Enum.each(rows, fn {seq, time, kind} ->
        :ok =
          SQL.execute(
            db,
            "INSERT INTO window_event(page,seq,kind,mono_us,utc_us,event_time,incarnation,foreground,status,observed_us) VALUES(#{id},#{seq},#{kind},#{time},#{time},0,1,1,'ok',#{time})"
          )
      end)
    end

    defp reader(db, elapsed) do
      started = System.monotonic_time(:microsecond) - elapsed

      credit = %{
        mode: :playback,
        run: "fixture-run",
        from_us: 100,
        to_us: 40_000_100,
        started_mono: started
      }

      start_supervised!({Receiver, {credit, self()}})
      # init installs the ordinary timer and process flags. Restore the test
      # process flags; drive read ticks synchronously without waiting on timers.
      sensitive = Process.flag(:sensitive, false)
      trap = Process.flag(:trap_exit, false)
      {:ok, state} = ReplayReader.init(%{})
      Process.flag(:sensitive, sensitive)
      Process.flag(:trap_exit, trap)
      %{state | db: db, run: credit.run, version: "fixture"}
    end

    defp tick(state) do
      assert {:noreply, next} = ReplayReader.handle_info(:read, state)
      :ok = GenServer.call(Session, :barrier)
      next
    end

    test "a frozen cursor without end evidence refuses completion even after time elapsed", %{
      db: db
    } do
      state = tick(reader(db, 50_000_000))
      assert state.initial_high == 2
      assert state.baseline_seq == 2
      assert state.baseline == :complete
      # A later commit is not allowed to extend the already frozen selection.
      page(db, 3, [{6, 40_000_100, 32_779}])
      state = tick(state)
      assert_receive {:ingested, "fixture-run", rows}
      assert Enum.map(rows, & &1.seq) == [3, 5]
      state = tick(state)
      assert state.last_status == :range_unavailable
      assert_receive {:finished, "fixture-run", :range_unavailable}
    end

    test "end evidence is not emitted and completion waits for the 1x endpoint", %{db: db} do
      page(db, 3, [{6, 40_000_100, 32_779}, {7, 40_000_101, 32_779}])
      state = tick(reader(db, 0))
      assert state.initial_high == 3
      state = tick(state)
      assert_receive {:ingested, "fixture-run", [context]}
      assert context.seq == 3
      assert [%{seq: 5, playback_offset: 20_000_000}] = state.pending.rows
      refute_received {:finished, _, _}

      state = tick(%{state | playback_start: System.monotonic_time(:microsecond) - 21_000_000})
      assert_receive {:ingested, "fixture-run", [%{seq: 5}]}
      state = tick(state)
      assert state.end_confirmed
      assert state.last_status == :playback_waiting_end
      refute_received {:ingested, _, _}
      refute_received {:finished, _, _}

      state = tick(%{state | playback_start: System.monotonic_time(:microsecond) - 41_000_000})
      assert state.last_status == :playback_complete
      assert_receive {:finished, "fixture-run", :playback_complete}
      refute_received {:ingested, _, _}
    end

    test "display layout and window state reconstruct without revealing a future sample", %{db: db} do
      :ok = SQL.execute(db, "DELETE FROM window_event; DELETE FROM page")
      page(db, 1, [{1, 10, 65_536}, {2, 11, 65_537}, {3, 12, 65_544},
        {4, 13, 65_545}, {5, 14, 65_546}, {6, 15, 65_538}])
      page(db, 2, [{7, 20_000_100, 65_544}, {8, 20_000_101, 65_545},
        {9, 20_000_102, 65_546}])
      page(db, 3, [{10, 40_000_100, 32_779}])

      :ok = SQL.execute(db, """
      UPDATE window_event SET status='observed;visible=1;placement=minimized;cloak=0' WHERE seq=2;
      UPDATE window_event SET x=-1920,y=0,w=1920,h=1080,mx=-1920,my=0,mw=1920,mh=1040,dpi=120,status='primary' WHERE seq=4;
      UPDATE window_event SET x=1,status='complete' WHERE seq=5;
      UPDATE window_event SET x=0,y=0,w=2560,h=1440,mx=0,my=0,mw=2560,mh=1400,dpi=144,status='primary' WHERE seq=8;
      UPDATE window_event SET x=1,status='complete' WHERE seq=9;
      """)

      state = tick(reader(db, 0))
      assert state.display_status == :complete
      assert state.display_complete_count == 1
      assert state.window_state_count == 1
      assert %{visibility: :visible_style, placement: "minimized", cloak: 0} = state.windows[1]
      state = tick(state)
      assert_receive {:ingested, "fixture-run", context}
      assert Enum.map(context, & &1.seq) == [2, 3, 4, 5]
      assert Enum.find(state.display_rows, &(&1.kind == :display_monitor)).geometry == [-1920, 0, 1920, 1080]
      assert state.display_complete_count == 1
      state = tick(%{state | playback_start: System.monotonic_time(:microsecond) - 21_000_000})
      assert_receive {:ingested, "fixture-run", actual}
      assert Enum.map(actual, & &1.seq) == [7, 8, 9]
      assert state.display_status == :complete
      assert state.display_complete_count == 2
      assert Enum.find(state.display_rows, &(&1.kind == :display_monitor)).geometry == [0, 0, 2560, 1440]
    end

    test "intentional exclusion remains visible; unknown loss still blocks replay" do
      gap = %{kind: :gap, utc_us: 90, last_us: 101, reason: "excluded_context"}
      later = %{kind: :window, utc_us: 130}
      assert {[], [^gap, ^later], nil} = ReplayReader.playback_slice([gap, later], 100, 200)
      witness = %{kind: :window, utc_us: 200}
      assert {[], [^gap, ^later], :playback_complete} =
               ReplayReader.playback_slice([gap, later, witness], 100, 200)
      lost_overlap = %{gap | reason: "queue_pressure"}
      assert {[], [^lost_overlap], :coverage_gap} =
               ReplayReader.playback_slice([lost_overlap, later], 100, 200)

      old_gap = %{gap | last_us: 99}
      assert {[^old_gap], [^later], nil} = ReplayReader.playback_slice([old_gap, later], 100, 200)

      lost = %{old_gap | reason: "queue_pressure"}
      assert {:error, :coverage_gap} = ReplayReader.playback_slice([lost, later], 100, 200)
    end

    test "a forward or backward clock step cannot certify the range end" do
      row = %{kind: :window, utc_us: 130}
      forward = %{kind: :clock, utc_us: 300}
      backward = %{kind: :clock, utc_us: 80}

      assert {[], [^row], :clock_or_recording_boundary} =
               ReplayReader.playback_slice([row, forward], 100, 200)

      assert {:error, :clock_or_recording_boundary} =
               ReplayReader.playback_slice([backward, row], 100, 200)
    end
  end
end
