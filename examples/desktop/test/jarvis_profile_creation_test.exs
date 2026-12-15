defmodule NookDesktop.JarvisProfileCreationTest do
  use ExUnit.Case, async: true, group: :desktop_application
  alias NookDesktop.JarvisHost.JournalProfile
  alias Jarvis.Journal
  alias Jarvis.Journal.Database
  alias NookDesktop.JarvisHost, as: H

  if match?({:win32, _}, :os.type()) do
    @profile_tags [live: true]
    @moduletag reason:
                 "Protected profile publication and restore require Windows ACLs and the signed NOOK_TEST_HELPER."
  else
    @profile_tags []
  end

  defp fixture(location \\ "profile") do
    dir = Path.expand(H.id(), System.tmp_dir!())
    File.mkdir!(dir)
    root = Path.join(dir, location)
    File.mkdir_p!(Path.dirname(root))

    on_exit(fn ->
      for path <- Path.wildcard(Path.join(root, "journal*.sqlite3")) do
        assert :ok = Database.seal(path)
      end

      File.rm_rf!(dir)
    end)

    guard = root <> ".guard"

    helper =
      case :os.type() do
        {:win32, _} ->
          for path <- [root, guard] do
            File.mkdir!(path)

            {_, 0} =
              System.cmd("icacls", [
                path,
                "/inheritance:r",
                "/grant:r",
                System.fetch_env!("USERNAME") <> ":(OI)(CI)F"
              ])
          end

          System.fetch_env!("NOOK_TEST_HELPER")

        _ ->
          for path <- [root, guard] do
            File.mkdir!(path)
            File.chmod!(path, 0o700)
          end

          nil
      end

    for name <- ~w(settings delivery imports jobs backups) do
      path = Path.join(root, name)
      File.mkdir!(path)
      if is_nil(helper), do: File.chmod!(path, 0o700)
    end

    profile = Path.join(root, "profile.json")
    File.write!(profile, "{}")
    if is_nil(helper), do: File.chmod!(profile, 0o600)

    JournalProfile.configured(
      %{dir: root, helper: helper, model: nil, models: [], qualified_models: []},
      %{}
    )
  end

  @tag @profile_tags
  test "expiry confirmation binds one session and advances the protected floor" do
    config = fixture()
    start_supervised!({H.ProfileOwner, config})
    session = start_supervised!({H.Session, activity: self()})
    assert {:ok, first} = NookDesktop.ControlFixture.desktop(session)
    assert {:ok, now} = H.ProfileOwner.clock(1)
    assert now > 0
    assert {:ok, %{due: [], affected: 0} = stale} = H.Session.clock_preview(first.token)
    refute Map.has_key?(stale, :digest)
    assert {:ok, second} = NookDesktop.ControlFixture.desktop(session)
    assert {:error, :denied} = H.Session.clock_confirm(second.token, stale.id)
    assert {:ok, current} = H.Session.clock_preview(second.token)
    assert :ok = H.Session.clock_confirm(second.token, current.id)
    assert {:error, :denied} = H.Session.clock_confirm(second.token, current.id)
    assert {:ok, cut} = H.ProfileOwner.clock(current.candidate)
    assert cut >= current.candidate
    assert {:ok, %{floor: ^cut}} = H.Session.clock_preview(second.token)
  end

  @tag @profile_tags
  test "stopped settings confirmation is session-bound and reopens the selected revision" do
    config = fixture()
    owner = start_supervised!({H.ProfileOwner, config}, restart: :temporary)
    session = start_supervised!({H.Session, activity: self()})
    assert {:ok, first} = NookDesktop.ControlFixture.desktop(session)
    assert {:ok, review} = H.Session.limits_review(first.token)
    assert review.available > 0 and review.database > 0
    assert {:ok, second} = NookDesktop.ControlFixture.desktop(session)
    changed = %{review.limits | "clock_jump_tolerance_us" => 40_000_000}
    assert {:error, :denied} = H.Session.limits_confirm(second.token, review.id, changed)
    assert {:ok, current} = H.Session.limits_review(second.token)
    ref = Process.monitor(owner)
    assert {:ok, :restart_required} = H.Session.limits_confirm(second.token, current.id, changed)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 10_000
    assert {:ok, %{revision: 2, limits: ^changed} = p} = JournalProfile.open(config)
    assert :ok = Database.close(p.db)
  end

  @tag @profile_tags
  test "profile reopen checks independent guard and immutable settings" do
    config = fixture()
    guard = config.guard_dir
    assert {:ok, p} = JournalProfile.open(config)
    assert :ok = Database.close(p.db)
    assert {:ok, reopened} = JournalProfile.open(config)
    assert reopened.profile == p.profile
    assert reopened.guard == p.guard
    assert :ok = Database.close(reopened.db)
    File.rm!(Path.join(guard, "guard.json"))
    assert {:error, :recovery_required} = JournalProfile.open(config)
  end

  @tag timeout: 90_000
  @tag @profile_tags
  test "settings activation survives reply loss and a revision-two restore" do
    config = fixture()
    assert {:ok, lock} = H.ProfileLock.open(config)

    try do
      check_activation(config, lock)
    after
      H.ProfileLock.close(lock)
    end
  end

  defp check_activation(config, lock) do
    assert {:ok, opened} = JournalProfile.open(config)
    p = Map.put(opened, :available_bytes, fn -> H.ProfileLock.available(lock, config) end)
    assert {:ok, free} = p.available_bytes.()
    assert free > p.limits["maintenance_reserve_bytes"]
    changed = %{p.limits | "clock_jump_tolerance_us" => 45_000_000}
    operation = H.id()

    assert {:error, :invalid_settings} =
             JournalProfile.activate_limits(config, p, H.id(), Map.put(changed, "project", true))

    assert {:ok, %{status: :activated, revision: 2}} =
             JournalProfile.activate_limits(config, p, operation, changed)

    assert {:ok, %{status: :replayed, revision: 2}} =
             JournalProfile.activate_limits(config, p, operation, changed)

    assert {:error, :conflict} =
             JournalProfile.activate_limits(config, p, H.id(), %{
               changed
               | "clock_jump_tolerance_us" => 30_000_000
             })

    assert :ok = Database.close(p.db)
    assert {:ok, %{revision: 2, limits: ^changed} = next} = JournalProfile.open(config)
    assert next.digest != p.digest
    assert {:ok, backup} = H.Backup.create(config, next)
    assert {:ok, preview} = H.Backup.preview(config, next, backup.id)
    assert {:ok, bytes} = H.PrivateFiles.read(config, config.guard_dir, "guard")

    assert {:ok, :restart_required} =
             H.Backup.stage(config, next, JSON.decode!(bytes), preview, 0)

    assert :ok = Database.close(next.db)
    assert {:ok, %{revision: 2, limits: ^changed} = restored} = JournalProfile.open(config)
    assert restored.digest == next.digest and restored.store != next.store
    assert {:ok, review} = H.Backup.retire_preview(config, restored, backup.id)
    assert {:ok, :retired} = H.Backup.retire(config, restored, review)
    assert :ok = Database.close(restored.db)
    name = Base.encode16(restored.digest, case: :lower)
    assert {:ok, path} = H.PrivateFiles.path(config.dir, name)
    File.rm!(path)
    assert {:error, :recovery_required} = JournalProfile.open(config)
  end

  @tag timeout: 90_000
  @tag @profile_tags
  test "only a fresh stopped review can retire the selected managed backup" do
    config = fixture()
    start_supervised!({H.ProfileOwner, config})
    session = start_supervised!({H.Session, activity: self()})
    assert {:ok, first} = NookDesktop.ControlFixture.desktop(session)
    assert {:ok, %{id: id}} = H.Session.backup_create(first.token)
    assert {:ok, [%{backup: ^id, bytes: bytes, state: :stored}]} = H.Session.backups(first.token)
    assert bytes > 0
    assert {:ok, stale} = H.Session.retire_preview(first.token, id)
    assert {:ok, second} = NookDesktop.ControlFixture.desktop(session)
    assert {:error, :denied} = H.Session.retire_confirm(second.token, stale.id)

    assert {:ok, %{backup: ^id, bytes: ^bytes} = review} =
             H.Session.retire_preview(second.token, id)

    refute Map.has_key?(review, :proof)
    root = Path.join([config.dir, "backups", id])
    foreign = Path.join(root, "unexpected")
    File.write!(foreign, "leave this file alone")
    assert {:error, :retirement_unavailable} = H.Session.retire_confirm(second.token, review.id)
    assert File.regular?(foreign)
    File.rm!(foreign)
    assert {:error, :denied} = H.Session.retire_confirm(second.token, review.id)
    assert {:ok, current} = H.Session.retire_preview(second.token, id)
    assert {:ok, :retired} = H.Session.retire_confirm(second.token, current.id)
    assert {:ok, []} = H.Session.backups(second.token)
    assert {:error, :restore_unavailable} = H.Session.restore_preview(second.token, id)
    assert File.regular?(Path.join(config.dir, "journal.sqlite3"))
  end

  @tag timeout: 90_000
  @tag @profile_tags
  test "an interrupted snapshot stays visible but cannot be restored or silently deleted" do
    config = fixture()
    assert {:ok, p} = JournalProfile.open(config)

    try do
      check_interrupted_snapshot(config, p)
    after
      assert :ok = Database.close(p.db)
    end
  end

  defp check_interrupted_snapshot(config, p) do
    id = H.id()
    stage = H.Backup.staging_path(config, p, id)
    File.mkdir!(stage)
    if is_nil(config.helper), do: File.chmod!(stage, 0o700)
    partial = Path.join(stage, "journal.sqlite3")
    File.write!(partial, "abc")
    File.write!(Path.join(stage, "settings.json.pending"), "d")

    assert {:ok, [%{backup: ^id, state: :pending, bytes: 4}]} = H.Backup.inventory(config)
    assert {:error, :restore_unavailable} = H.Backup.preview(config, p, id)
    assert {:ok, %{id: stored}} = H.Backup.create(config, p)
    assert {:ok, %{cut: nil} = review} = H.Backup.retire_preview(config, p, id)
    File.write!(partial, "xyz")
    assert {:error, :retirement_unavailable} = H.Backup.retire(config, p, review)
    assert File.read!(partial) == "xyz"

    assert {:error, :retirement_unavailable} =
             H.Backup.retire_preview(config, %{p | profile: H.id()}, id)

    extra = Path.join(stage, "unrecognized")
    File.write!(extra, "keep")
    assert {:error, :inventory_unavailable} = H.Backup.inventory(config)
    assert {:error, :retirement_unavailable} = H.Backup.retire_preview(config, p, id)
    File.rm!(extra)
    assert {:ok, updated} = H.Backup.retire_preview(config, p, id)
    assert {:ok, :retired} = H.Backup.retire(config, p, updated)
    refute File.exists?(stage)
    assert {:ok, [%{backup: ^stored, state: :stored}]} = H.Backup.inventory(config)
    assert {:ok, _} = H.Backup.preview(config, p, stored)
  end

  @tag timeout: 90_000
  @tag @profile_tags
  test "an interrupted retirement can finish without restoring or deleting unrelated bytes" do
    config = fixture()
    assert {:ok, p} = JournalProfile.open(config)
    assert {:ok, %{id: id}} = H.Backup.create(config, p)
    root = Path.join([config.dir, "backups", id])
    assert {:ok, review} = H.Backup.retire_preview(config, p, id)
    staged = root <> ".retiring"
    File.rename!(root, staged)
    File.rm!(Path.join(staged, "journal.sqlite3"))
    assert {:error, :restore_unavailable} = H.Backup.preview(config, p, id)
    assert {:error, :retirement_unavailable} = H.Backup.retire(config, p, review)
    assert {:ok, [%{state: :retiring, backup: ^id}]} = H.Backup.inventory(config)
    assert {:ok, resume} = H.Backup.retire_preview(config, p, id)
    assert {:ok, :retired} = H.Backup.retire(config, p, resume)
    refute File.exists?(staged)
    File.mkdir!(staged)
    assert {:ok, []} = H.Backup.inventory(config)
    assert File.dir?(staged)

    # An empty retiring directory still occupies a slot in the bounded scan.
    for _ <- 1..255 do
      File.mkdir!(Path.join([config.dir, "backups", H.id() <> ".retiring"]))
    end

    assert {:error, :inventory_full} = H.Backup.create(config, p)
    assert {:ok, []} = H.Backup.inventory(config)
    assert :ok = Database.close(p.db)
  end

  @tag @profile_tags
  test "managed restore authenticates an exact snapshot and publishes a fresh store" do
    config = fixture()
    root = config.dir
    guard = config.guard_dir
    assert {:ok, p} = JournalProfile.open(config)
    assert {:ok, snapshot} = H.Backup.create(config, p)
    assert {:ok, %{losses: []} = stale} = H.Backup.preview(config, p, snapshot.id)
    assert {:ok, bytes} = H.PrivateFiles.read(config, guard, "guard")
    add_gap(config, p)
    assert {:error, :stale_preview} = H.Backup.stage(config, p, JSON.decode!(bytes), stale, 0)

    assert {:ok, %{losses: [%{first: 1, last: 6}]} = preview} =
             H.Backup.preview(config, p, snapshot.id)

    assert preview.cut == preview.current_cut
    assert {:ok, :restart_required} = H.Backup.stage(config, p, JSON.decode!(bytes), preview, 0)
    assert :ok = Database.close(p.db)
    assert {:ok, reopened} = JournalProfile.open(config)

    assert reopened.profile == p.profile and reopened.guard == p.guard and
             reopened.store != p.store

    assert not File.exists?(Path.join(root, "journal.sqlite3"))
    assert :ok = Database.close(reopened.db)
    assert {:ok, again} = JournalProfile.open(config)
    assert again.store == reopened.store
    assert :ok = Database.close(again.db)
  end

  if match?({:win32, _}, :os.type()) do
    @measured {"desktop", "native", "measured"}

    @tag :activity_lab_qualification
    @tag timeout: 240_000
    test "local Activity Lab publishes volatile fictional interpretation and revokes on lock" do
      {model, digest} = lab_model()

      base = %{
        fixture("Menu Nook/Jarvis")
        | model: model,
          models: [model],
          qualified_models: [model]
      }

      trace_dir = Path.join(Path.dirname(base.dir), "qa-trace")
      File.mkdir!(trace_dir)

      config =
        base
        |> JournalProfile.configured(%{"context_model_digest" => digest})
        |> Map.put(:trace_dir, trace_dir)

      {host, session} = start_paired_host(config, :editor)
      assert_lab_context(config.context_route)
      lab = H.ActivityLab.Session
      await_host(fn -> lab.subscribe(session.token, true) == :ok end)
      entry = await_lab(session.token, System.monotonic_time(:millisecond) + 150_000)
      assert %{status: :published, answer: %{provenance: :experimental}} = entry
      assert Enum.any?(entry.evidence, fn {_, row} -> row.origin == :simulated end)
      assert Enum.all?(entry.evidence, fn {_, row} -> row.origin == :simulated end)
      assert {:ok, view} = lab.snapshot(session.token)
      assert {:ok, :pending} = lab.snapshot(session.token)
      assert {:error, :denied} = lab.ack(session.token, view.run, view.frame, view.revision, nil)

      assert {:error, :denied} =
               lab.ack(session.token, "stale-run", view.frame, view.revision, entry.id)

      assert :ok = ack_lab(session.token, view)
      assert {:error, :denied} = ack_lab(session.token, view)
      assert {:ok, outstanding} = lab.snapshot(session.token)
      assert :ok = lab.visibility(session.token, true)
      assert {:ok, :pending} = lab.snapshot(session.token)
      assert :ok = lab.visibility(session.token, false)
      assert {:error, :denied} = ack_lab(session.token, outstanding)
      assert {:ok, :hidden} = lab.snapshot(session.token)
      assert :ok = lab.visibility(session.token, true)
      assert :ok = lab.mark(session.token, entry.id, :useful)
      assert {:ok, marked} = lab.snapshot(session.token)
      assert marked.frame != outstanding.frame
      assert Enum.any?(marked.history, &(&1.id == entry.id and &1.mark == :useful))
      assert "+" = native_command(host, "lock")
      await_host(fn -> lab.snapshot(session.token) == {:error, :denied} end)
      assert_receive :lab_invalidated, 5_000
      assert {:error, :denied} = lab.mark(session.token, entry.id, :wrong)
      await_lab_history(System.system_time(:millisecond))
      stop_supervised!(H.Supervisor)
      stop_supervised!(Agent)
      assert_lab_private(config.dir, trace_dir, entry.evidence)

      IO.puts(
        "PASS: local experimental publication, review, lock revocation and journal/trace marker absence"
      )
    end

    test "experimental privacy scan rejects missing required files and leaked markers" do
      dir = Path.join(System.tmp_dir!(), H.id())
      File.mkdir!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      path = Path.join(dir, "privacy-fixture")
      markers = ["LAB_PRIVACY_FIXTURE_MARKER"]

      assert :ok = assert_lab_file_private(path, markers, :optional)

      assert_raise ExUnit.AssertionError, fn ->
        assert_lab_file_private(path, markers, :required)
      end

      File.write!(path, "unrelated fixture bytes")
      assert :ok = assert_lab_file_private(path, markers, :required)
      File.write!(path, hd(markers))

      assert_raise ExUnit.AssertionError, fn ->
        assert_lab_file_private(path, markers, :optional)
      end
    end

    defp await_lab_history(since) do
      await_host(
        fn ->
          snapshot = H.DesktopTrace.snapshot()
          written = snapshot[:history_last_write_ms]
          snapshot[:history] == :ok and is_integer(written) and written >= since
        end,
        800
      )
    end

    defp lab_model do
      assert {:ok, _} = Application.ensure_all_started(:ollixir)

      case {System.get_env("NOOK_QA_ACTIVITY_MODEL"), System.get_env("NOOK_QA_ACTIVITY_DIGEST")} do
        {model, digest} when is_binary(model) and is_binary(digest) ->
          assert {:ok, [^model]} = NookDesktop.JarvisConfig.models(model)
          assert Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)
          {model, digest}

        {nil, nil} ->
          NookDesktop.ControlFixture.local_model()

        _ ->
          flunk("Incomplete fixture model identity")
      end
    end

    defp assert_lab_context(route) do
      assert Jarvis.Cognition.ModelIdentity.current?(route)

      case Jarvis.Cognition.ModelIdentity.context_limit(route) do
        {:ok, context} ->
          IO.puts("Exact local context ceiling: #{context}")

        {:error, _} ->
          flunk("Local context metadata unavailable; stages #{inspect(lab_metadata_health())}")
      end
    end

    defp lab_metadata_health do
      Jarvis.Diagnostics.snapshot(1024)
      |> Map.get("events", [])
      |> Enum.filter(&(&1["event"] == "activity_lab" and &1["stage"] == "context_metadata"))
      |> Enum.frequencies_by(&{&1["status"], &1["reason"], &1["count"]})
    end

    defp report_lab_attempts do
      snapshot = Jarvis.Diagnostics.snapshot(1024)

      events =
        snapshot
        |> Map.get("events", [])
        |> Enum.filter(&(&1["event"] == "activity_lab" and lab_attempt_stage?(&1)))
        |> Enum.take(-80)

      summary = Map.take(snapshot, ~w(available last_seq overwritten snapshot_gaps))
      IO.puts("Activity Lab attempt trace: " <> JSON.encode!(Map.put(summary, "events", events)))
    end

    defp lab_attempt_stage?(row) do
      row["stage"] in ~w(context_metadata context_budget provider_start provider_result provider_exception response_check capacity_yield issued returned uncertain validated settled)
    end

    defp lab_waiting?(view, deadline) do
      System.monotonic_time(:millisecond) < deadline and
        not Enum.any?(view.history, &(&1.status == :model_quarantined))
    end

    defp ack_lab(token, view) do
      entry = Enum.find(view.history, &(&1.status == :published and not is_nil(&1.answer)))
      H.ActivityLab.Session.ack(token, view.run, view.frame, view.revision, entry && entry.id)
    end

    defp await_lab(token, deadline) do
      assert {:ok, view} = H.ActivityLab.Session.snapshot(token)
      assert :ok = ack_lab(token, view)

      case Enum.find(view.history, &(&1.status == :published and not is_nil(&1.answer))) do
        nil ->
          if lab_waiting?(view, deadline) do
            Process.sleep(250)
            await_lab(token, deadline)
          else
            report_lab_attempts()
            statuses = Enum.frequencies_by(view.history, & &1.status)

            flunk(
              "No published experiment result; dispositions #{inspect(statuses)}; counts #{inspect(view.counts)}; metadata #{inspect(lab_metadata_health())}"
            )
          end

        entry ->
          report_lab_attempts()
          entry
      end
    end

    defp assert_lab_private(dir, trace_dir, evidence) do
      documents =
        evidence
        |> Enum.map(fn {_, row} -> row[:document] end)
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      assert documents != []

      database = Path.join(dir, "journal.sqlite3")
      trace = Path.join(trace_dir, "desktop-trace.jsonl")
      replay = Path.join(dir <> ".replay", "replay.sqlite3")

      assert_lab_file_private(database, documents, :required)
      scan_lab_sidecars(database, documents)
      assert :ok = Database.seal(database)
      assert_lab_file_private(database, documents, :required)
      scan_lab_sidecars(database, documents)
      assert_lab_file_private(trace, documents, :required)
      assert_lab_file_private(trace <> ".1", documents, :optional)
      assert_lab_file_private(replay, documents, :optional)
      scan_lab_sidecars(replay, documents)
    end

    defp scan_lab_sidecars(path, documents) do
      for suffix <- ~w(-wal -shm -journal) do
        assert_lab_file_private(path <> suffix, documents, :optional)
      end
    end

    defp assert_lab_file_private(path, documents, presence) do
      case File.read(path) do
        {:ok, bytes} ->
          found = :binary.match(bytes, documents)

          assert found == :nomatch,
                 "Fictional document identity appeared in a fixture persistent store"

          :ok

        {:error, :enoent} when presence == :optional ->
          # SQLite can unlink a sidecar as the final connection shuts down.
          # The required main database is scanned again after sealing.
          :ok

        {:error, reason} ->
          flunk("Required privacy scan failed: #{inspect(reason)}")
      end
    end

    @tag :live
    test "live-only button actions never enter the retained stream" do
      config = fixture()
      {reader, spec} = native_reader(config)
      page = read_native(reader, spec)
      assert [%{kind: "desktop.lifecycle"}, %{reason: "unavailable"}] = page.items
      assert {:ok, ^reader} = H.NativeSource.ack(reader, page)
      assert :empty = H.NativeSource.next(reader, %{}, spec)
    end

    @tag :live
    test "a button sequence survives journal reopen before native acknowledgement" do
      config =
        JournalProfile.configured(fixture(), %{
          "retain_desktop_activity" => true,
          "source_purposes" => [
            %{"stream" => Tuple.to_list(@measured), "purposes" => ["saved_read", "answer"]}
          ]
        })

      {reader, spec} = native_reader(config)
      assert {:ok, lock} = H.ProfileLock.open(config)

      try do
        {p, gen} = open_writer(config, lock)
        initial = read_native(reader, spec)
        commit_page(p, gen, initial)
        assert {:ok, ^reader} = H.NativeSource.ack(reader, initial)
        first = read_native(reader, spec)
        receipt = commit_page(p, gen, first)
        close_writer(p, gen)

        {p, gen} = open_writer(config, lock)
        assert ^first = read_native(reader, spec)
        assert ^receipt = commit_page(p, gen, first)
        assert {:ok, ^reader} = H.NativeSource.ack(reader, first)

        remaining =
          for _ <- 1..3 do
            page = read_native(reader, spec)
            result = commit_page(p, gen, page)
            assert {:ok, ^reader} = H.NativeSource.ack(reader, page)
            result
          end

        assert :empty = H.NativeSource.next(reader, %{}, spec)
        close_writer(p, gen)
        check_actions(config, [receipt | remaining])
      after
        H.ProfileLock.close(lock)
      end
    end

    @tag :live
    test "the current host observes private window changes and serves committed native actions" do
      config =
        JournalProfile.configured(fixture(), %{
          "retain_desktop_activity" => true,
          "source_purposes" => [%{"stream" => Tuple.to_list(@measured), "purposes" => ["answer"]}]
        })

      {host, session} = start_paired_host(config)
      activity = fn -> H.Session.activity(session.token) end
      await_host(fn -> match?({:ok, [%{measured: %{role: :queue_ack}}]}, activity.()) end)
      assert {:ok, [%{measured: %{window: a, recent: rows}}]} = activity.()

      assert Enum.all?(rows, &(&1.window == a and &1.observed_us > 0))

      assert Enum.map(rows, & &1.role) == [
               :focus,
               :invoke,
               :blocker,
               :invoke,
               :queue_ack
             ]

      start_console()
      page = console_page(session)
      assert page =~ "Observing this desktop"
      assert page =~ "Ask Jarvis"
      refute page =~ "Pairing code"
      assert "+" = native_command(host, "switch")

      # Both intervening windows are activated and left before the next
      # request. Sampling the last foreground alone cannot recover this.
      await_host(fn ->
        case activity.() do
          {:ok, [%{measured: %{window: ^a, role: :focus, recent: events}}]} ->
            length(events) == 8

          _ ->
            false
        end
      end)

      assert {:ok, [%{measured: %{recent: events}}]} = activity.()

      assert [%{role: :focus, window: b}, %{role: :focus, window: c}, %{role: :focus, window: ^a}] =
               Enum.take(events, -3)

      assert length(Enum.uniq([a, b, c])) == 3
      refute console_page(session) =~ "Local model disabled"
      times = Enum.map(events, & &1.observed_us)
      assert times == Enum.sort(times)

      assert "+" = native_command(host, "protected")

      await_host(fn ->
        match?({:ok, [%{measured: %{window: "unknown", role: :gap}}]}, activity.())
      end)

      search = fn -> H.Session.answer(session.token, "desktop", "invoke blocker queue") end
      await_host(fn -> match?({:ok, %{entries: [_, _, _, _]}}, search.()) end)
      assert {:ok, %{entries: hits}} = search.()
      assert Enum.all?(hits, &(JSON.decode!(&1.bytes)["window"] == a))

      await_host(fn ->
        match?(
          %{
            state: :armed,
            native: %{"actions" => 4, "saved" => 4},
            host: %{invoke: 2, blocker: 1, queue_ack: 1}
          },
          H.Trace.snapshot()["desktop"]
        )
      end)

      %{native: native, host: host_counts} = H.DesktopTrace.snapshot()
      assert native["invocations"] >= 2 and native["statuses"] >= 2
      assert host_counts.items >= 4 and host_counts.pages > 0
      assert "+" = native_command(host, "lock")
      await_host(fn -> match?({:error, _}, activity.()) end)
      await_host(fn -> H.DesktopTrace.snapshot().state == :locked end)

      await_host(fn ->
        match?(%{transport_paused: true, persistence_pending: false}, H.Activity.status())
      end)

      assert {:error, _} = search.()
      assert "+" = native_command(host, "unlock")
      await_host(fn -> match?(%{phase: :armed}, H.Activity.status()) end)
      assert {:ok, fresh, _} = H.Session.open()
      refute fresh.token == session.token

      assert {:ok, %{measured: %{"fields" => %{"role" => "queue_ack"}}}} =
               H.Session.working(fresh.token, "desktop")
    end

    @tag :slow
    @tag timeout: 90_000
    test "the paired live reader interprets Windows actions without retaining them" do
      {model, digest} = NookDesktop.ControlFixture.local_model()

      base = %{
        fixture("Menu Nook/Jarvis")
        | model: model,
          models: [model],
          qualified_models: [model]
      }

      config =
        JournalProfile.configured(base, %{
          "context_model_digest" => digest,
          "source_purposes" => [
            %{"stream" => ["desktop", "native", "live"], "purposes" => ["interpret"]}
          ]
        })

      {_host, session} = start_paired_host(config)
      activity = fn -> H.Session.activity(session.token) end

      await_host(
        fn ->
          match?({:ok, [%{model: :accepted, measured: %{role: :queue_ack}}]}, activity.())
        end,
        600
      )

      assert {:ok,
              [
                %{
                  relation: :queued,
                  completion: :unknown,
                  refs: ~w(f4 f5),
                  measured: %{recent: rows}
                }
              ]} = activity.()

      assert Enum.map(rows, & &1.role) == [:focus, :invoke, :blocker, :invoke, :queue_ack]

      assert {:ok, %{measured: nil, measured_through: 0, units: units, tasks: []}} =
               H.Session.working(session.token, "desktop")

      assert units == %{}
      start_console()
      assert console_page(session) =~ "No work action recorded yet"
      assert H.Activity.pause() in [:ok, {:error, :persistence_pending}]
    end

    @tag :live
    test "an unavailable pinned model leaves the Windows episode visible and pending" do
      config = retained_config(identity: {"qwen3:14b", String.duplicate("0", 64)})
      {_host, session} = start_paired_host(config)
      view = fn -> H.Session.working(session.token, "desktop") end

      await_host(
        fn ->
          match?({:ok, %{units: %{"pending" => %{observations: 4, failed: 4}}}}, view.())
        end,
        400
      )

      assert {:ok,
              %{
                measured: %{"fields" => %{"role" => "queue_ack"}},
                interpreted_through: 0,
                tasks: []
              }} = view.()

      start_console()
      page = console_page(session)
      assert page =~ "Control reported queued"

      assert Enum.any?(
               H.Trace.snapshot()["events"],
               &(&1["event"] == "inference_finished" and
                   &1["reason"] == "model_identity_unavailable")
             )

      assert page =~ "4 observations pending interpretation"
      assert page =~ "last interpretation attempt failed for 4"
      assert H.Activity.pause() in [:ok, {:error, :persistence_pending}]
    end

    @tag :slow
    @tag timeout: 120_000
    test "local Qwen interprets the retained native episode without an owner request" do
      config = retained_config()

      {_host, session} = start_paired_host(config)
      view = fn -> H.Session.working(session.token, "desktop") end

      await_host(fn ->
        match?({:ok, %{measured: %{"fields" => %{"role" => "queue_ack"}}}}, view.())
      end)

      assert {:ok, %{measured_through: measured}} = view.()

      await_host(
        fn ->
          match?(
            {:ok, %{interpreted_through: ^measured, interpreted: %{"basis" => "inferred"}}},
            view.()
          )
        end,
        1400
      )

      assert {:ok, %{tasks: [%{id: task}]}} = view.()

      assert Enum.any?(
               H.Trace.snapshot()["events"],
               &(&1["event"] == "interpretation_finished" and &1["task_revisions"] == 1)
             )

      before = resume_task(session, task)
      assert before.guidance == :check_queue

      assert [
               %{field: "activity", excerpts: queued},
               %{field: "stage", value: %{"value" => "retry"}, excerpts: retry}
             ] = before.claims

      assert Enum.map(queued, &JSON.decode!(&1.bytes)["role"]) == ~w(invoke queue_ack)
      assert Enum.map(retry, &JSON.decode!(&1.bytes)["role"]) == ~w(invoke blocker invoke)
      assert List.last(retry).id == hd(queued).id
      correction = %{field: "activity", value: "Check whether the queued export ran"}

      assert {:ok, %{revision: revised}} =
               H.Session.correct_task(session.token, "desktop", task, before.revision, correction)

      assert H.Activity.pause() in [:ok, {:error, :persistence_pending}]
      await_host(fn -> not H.Activity.status().persistence_pending end)
      stop_supervised!(H.Supervisor)
      stop_supervised!(Agent)
      {_host, reopened} = start_paired_host(config, :disarmed)
      assert H.Activity.status().transport_paused
      assert {:error, _} = H.Session.activity(reopened.token)

      assert %{guidance: :check_queue, claims: claims, originals: originals} =
               resume_task(reopened, task, before.cut)

      assert claims == before.claims
      assert originals == before.originals

      assert %{
               revision: ^revised,
               guidance: :insufficient,
               claims: [%{field: "activity", value: owner, excerpts: []}, _]
             } =
               resume_task(reopened, task)

      assert owner["basis"] == "owner_declared" and owner["value"] == correction.value
      withdraw_and_check(reopened, config, hd(queued).id, task, before.cut)
    end

    defp retained_config(options \\ []) do
      {model, digest} =
        Keyword.get_lazy(options, :identity, &NookDesktop.ControlFixture.local_model/0)

      memory = options[:memory]
      editors = Keyword.get(options, :editors, [])

      base = %{
        fixture("Menu Nook/Jarvis")
        | model: model,
          models: [model],
          qualified_models: [model]
      }

      extra = if memory, do: ["project"], else: []

      if memory do
        File.write!(
          Path.join(base.dir, "hindsight.key"),
          System.fetch_env!("HINDSIGHT_API_TENANT_API_KEY")
        )
      end

      JournalProfile.configured(base, %{
        "context_model_digest" => digest,
        "retain_desktop_activity" => true,
        "hindsight" => memory,
        "editors" => Enum.map(editors, &elem(&1, 0)),
        "source_purposes" => [
          %{
            "stream" => Tuple.to_list(@measured),
            "purposes" => extra ++ ["interpret", "answer", "saved_read"]
          }
          | Enum.map(editors, fn {%{"id" => id}, purposes} ->
              %{"stream" => ["desktop", id, "editor"], "purposes" => ["saved_read" | purposes]}
            end)
        ]
      })
    end

    @tag :slow
    @tag timeout: 120_000
    test "a delayed queue acknowledgement resumes the retry across an unrelated editor interruption" do
      diversion = %{"id" => H.id(), "uri" => "file:///synthetic/garden.txt"}
      {config, task, before, linked, _} = linked_sessions(nil, diversion)
      stop_host()
      {_host, reopened} = start_paired_host(config, :disarmed)
      assert resume_task(reopened, task, before.cut).claims == before.claims
      recovered = resume_task(reopened, task)
      assert recovered.revision == linked.revision
      assert recovered.claims == linked.claims
      dashboard = console_page(reopened)
      assert dashboard =~ "What changed and where should I resume?"
      refute dashboard =~ "Save correction"
      refute dashboard =~ "Select linked passage"
      refute dashboard =~ "Search selected local memory"
      assert recovered.guidance == :review_resource
      assert length(recovered.originals) == length(before.originals) + 1
      assert [%{kind: "editor.change"} | _] = recovered.originals

      assert {:ok, %{entries: [%{id: unrelated}]}} =
               H.Session.answer(reopened.token, "desktop", "cedarhouse")

      refute Enum.any?(recovered.originals, &(&1.id == unrelated))

      page =
        post_console(reopened, %{
          "action" => "resume_task",
          "task" => task,
          "cut" => "",
          "through" => ""
        })

      assert page =~ "Start with the passage you linked"
      [latest, earlier] = String.split(page, "Evidence from earlier revisions")
      assert latest =~ "What changed in this revision"
      assert latest =~ "Reconcile the atlasbatch export"
      refute latest =~ "Control reported queued"
      assert earlier =~ "Control reported queued"
      refute earlier =~ "Reconcile the atlasbatch export"
    end

    @question "Which submission awaited processing? What reconciliation remains?"

    @tag :hindsight
    @tag timeout: 420_000
    test "paired memory distinguishes direct recall from locally linked evidence across sessions" do
      memory = %{
        "image" => System.fetch_env!("TRIAL_BUILD"),
        "openapi" => System.fetch_env!("TRIAL_SPEC")
      }

      {config, task, _, linked, session} = linked_sessions(memory)
      assert {:ok, %{entries: []}} = H.Session.answer(session.token, "desktop", @question)
      dashboard = console_page(session)
      assert dashboard =~ "Save correction"
      assert dashboard =~ "Select linked passage and label"
      assert dashboard =~ "Search selected local memory"
      select_claim(session, task, linked, "resource")
      answer = await_memory(session, 2, 150)
      assert Enum.any?(answer.entries, &(&1.discovery == :semantic_candidate))

      assert Enum.all?(answer.entries, fn
               %{discovery: :semantic_candidate} -> true
               %{discovery: :owner_link, kind: "editor.change"} -> true
               _ -> false
             end)

      expected =
        for c <- linked.claims, c.field in ["activity", "resource"], e <- c.excerpts, do: e.id

      report_recall(@question, answer)

      for question <- [
            "Which submission awaited processing?",
            "What reconciliation remains?",
            "How should I balance the batch before another attempt?",
            "Where do penguins nest?"
          ] do
        assert {:ok, result} = H.Session.semantic_answer(session.token, "desktop", question)
        report_recall(question, result)
      end

      check_memory_outage(session)
      check_memory_removal(config, task, linked, session)

      assert Enum.sort(Enum.map(answer.entries, & &1.id)) == Enum.sort(expected),
             "Recalled #{inspect(Enum.map(answer.entries, & &1.kind))} across #{inspect(answer.memory_coverage)}"
    end

    defp report_recall(question, result) do
      hits = Enum.map(result.entries, &{&1.discovery, &1.kind})
      IO.puts("#{question} #{inspect(hits)} #{inspect(result.memory_coverage)}")
    end

    defp check_memory_outage(session) do
      marker = System.fetch_env!("TRIAL_OUTAGE_FILE")
      File.touch!(marker)

      try do
        page = post_console(session, %{"action" => "semantic_answer", "question" => "atlasbatch"})
        assert page =~ "Memory search is unavailable. Showing local search results only."
        assert page =~ "2 failed. 0 skipped."
        assert page =~ "Found by local text search"
        assert page =~ "Reconcile the atlasbatch export"
        refute page =~ "Found by memory search"
      after
        File.rm!(marker)
      end

      assert {:ok, %{memory: :available, memory_coverage: %{queried: 2, failed: 0}}} =
               H.Session.semantic_answer(session.token, "desktop", @question)
    end

    defp check_memory_removal(config, task, linked, session) do
      correction = %{field: "resource", value: "These notes belong to a different export"}

      assert {:ok, _} =
               H.Session.correct_task(session.token, "desktop", task, linked.revision, correction)

      assert {:ok, %{entries: remaining, memory_coverage: %{eligible: 1}}} =
               H.Session.semantic_answer(session.token, "desktop", @question)

      assert length(remaining) == 2
      refute Enum.any?(remaining, &(&1.kind == "editor.change"))
      await_banks(session, ["retired", 1], 45)
      stop_host()
      {_host, stopped} = start_paired_host(config, :disarmed)
      assert {:ok, preview} = H.Session.forget_preview(stopped.token, hd(remaining).id)
      assert :ok = H.Session.forget_confirm(stopped.token, preview.id)
      stop_supervised!(H.Supervisor)
      stop_supervised!(Agent)
      {_host, fresh} = start_paired_host(config, :editor)

      assert {:ok, %{entries: [], memory: :no_eligible_generation}} =
               H.Session.semantic_answer(fresh.token, "desktop", @question)

      await_banks(fresh, ["retired", 2], 45)
    end

    defp select_claim(session, task, view, field) do
      claim = Enum.find(view.claims, &(&1.field == field))

      assert {:ok, %{selection: _}} =
               H.Session.select_memory(
                 session.token,
                 "desktop",
                 task,
                 view.revision,
                 claim.artifact
               )
    end

    defp await_memory(session, count, attempts) do
      await_banks(session, ["ready", count], attempts)

      assert {:ok, %{memory: :available, memory_coverage: %{queried: ^count}} = answer} =
               H.Session.semantic_answer(session.token, "desktop", @question)

      answer
    end

    defp await_banks(session, expected, attempts) do
      assert {:ok, view} = H.Session.working(session.token, "desktop")

      cond do
        expected in view.memory ->
          :ok

        attempts == 0 ->
          flunk("Expected #{inspect(expected)} in #{inspect(view.memory)}")

        true ->
          Process.sleep(1000)
          await_banks(session, expected, attempts - 1)
      end
    end

    defp linked_sessions(memory, diversion \\ nil) do
      editor = %{"id" => H.id(), "uri" => "file:///synthetic/export-notes.txt"}
      notes = {editor, if(memory, do: ["project"], else: [])}
      editors = if diversion, do: [notes, {diversion, ["interpret"]}], else: [notes]
      config = retained_config(editors: editors, memory: memory)
      {host, session} = start_paired_host(config, :split)
      view = fn -> H.Session.working(session.token, "desktop") end

      await_host(
        fn ->
          match?(
            {:ok, %{tasks: [%{claims: [%{field: "stage", value: %{"value" => "retry"}}]}]}},
            view.()
          )
        end,
        800
      )

      assert {:ok, %{tasks: [%{id: task, claims: [stage]}]}} = view.()
      if diversion, do: interrupt_export(config, diversion, session, task)
      assert "+" = native_command(host, "acknowledge")

      await_host(
        fn ->
          match?(
            {:ok,
             %{
               measured: %{"fields" => %{"role" => "queue_ack"}},
               measured_through: cut,
               interpreted_through: cut
             }},
            view.()
          )
        end,
        800
      )

      assert {:ok, %{tasks: tasks}} = view.()
      assert %{claims: [%{field: "activity"}, ^stage]} = Enum.find(tasks, &(&1.id == task))

      assert %{guidance: :check_queue, claims: [%{excerpts: queued}, %{excerpts: retry}]} =
               resume_task(session, task)

      assert List.last(retry).id == hd(queued).id
      before = resume_task(session, task)

      if memory do
        select_claim(session, task, before, "activity")
        assert %{entries: [_, _]} = await_memory(session, 1, 150)
      end

      stop_host()
      {_host, second} = start_paired_host(config, :editor)
      note = "Reconcile the atlasbatch export before retrying."
      send_editor_note(config, editor, note)

      assert {:ok, %{entries: [%{bytes: ^note}]}} =
               H.Session.answer(second.token, "desktop", "atlasbatch")

      assert resume_task(second, task).revision == before.revision
      linked = link_editor_evidence(second, task)
      {config, task, before, linked, second}
    end

    @garden "Cedarhouse garden plan. Transplant the tomato seedlings into larger pots."

    defp interrupt_export(config, editor, session, task) do
      before = resume_task(session, task)

      {other, original} = interpret_note(config, editor, session, @garden, "cedarhouse")
      refute other == task
      assert resume_task(session, task).revision == before.revision
      assert [%{id: ^original}] = resume_task(session, other).originals
    end

    defp stop_host do
      assert H.Activity.pause() in [:ok, {:error, :persistence_pending}]
      await_host(fn -> not H.Activity.status().persistence_pending end)
      stop_supervised!(H.Supervisor)
      stop_supervised!(Agent)
    end

    @tag :slow
    @tag timeout: 150_000
    test "an exact document continues one inferred task across signed editor bindings and restart" do
      first = %{"id" => H.id(), "uri" => "file:///synthetic/garden.txt"}
      second = %{first | "id" => H.id()}
      config = retained_config(editors: [{first, ["interpret"]}, {second, ["interpret"]}])
      {_host, session} = start_paired_host(config, :editor)
      {task, original} = interpret_note(config, first, session, @garden, "cedarhouse")
      before = resume_task(session, task)
      assert [%{id: ^original}] = before.originals
      stop_host()

      {_host, reopened} = start_paired_host(config, :editor)
      expanded = @garden <> " Check transplant drainage before watering."
      {continued, next} = interpret_note(config, second, reopened, expanded, "drainage")
      assert continued == task
      current = resume_task(reopened, task)
      refute current.revision == before.revision
      assert [%{id: ^next}, %{id: ^original}] = current.originals
      assert resume_task(reopened, task, before.cut).originals == before.originals
      start_console()

      page =
        post_console(reopened, %{
          "action" => "resume_task",
          "task" => task,
          "cut" => "",
          "through" => ""
        })

      assert page =~ ~r/<ins>\s*Check transplant drainage before watering\.<\/ins>/
      stop_host()
    end

    def interpretation_event(
          _,
          _,
          %{conf: %{name: {Jarvis.WorkQueue, gate, _}}, job: %{queue: "cognition"}, state: state},
          {gate, pid, ref}
        ) do
      send(pid, {ref, state})
    end

    def interpretation_event(_, _, _, _), do: :ok

    defp interpret_note(config, editor, session, note, term) do
      ref = make_ref()
      events = [[:oban, :job, :stop], [:oban, :job, :exception]]

      :ok =
        :telemetry.attach_many(
          ref,
          events,
          &__MODULE__.interpretation_event/4,
          {H.ProfileOwner.instance(), self(), ref}
        )

      try do
        send_editor_note(config, editor, note)
        assert {:ok, %{entries: [%{id: id}]}} = H.Session.answer(session.token, "desktop", term)
        await_citation(session, id, ref, System.monotonic_time(:millisecond) + 55_000)
      after
        :telemetry.detach(ref)
      end
    end

    # Other streams may advance the measured head after the note. Require
    # the specific original as direct claim support, regardless of later work.
    defp await_citation(session, id, ref, deadline) do
      receive do
        {^ref, :snoozed} ->
          await_citation(session, id, ref, deadline)

        {^ref, state} ->
          assert state == :success, "Interpretation job ended with #{state}"
          assert {:ok, view} = H.Session.working(session.token, "desktop")

          matches =
            for task <- view.tasks,
                claim <- task.claims,
                citation <- claim.value["support"],
                citation["original"] == id,
                do: task.id

          case Enum.uniq(matches) do
            [task] -> {task, id}
            [] -> await_citation(session, id, ref, deadline)
            _ -> flunk("Multiple tasks claimed the editor note")
          end
      after
        max(0, deadline - System.monotonic_time(:millisecond)) ->
          assert {:ok, view} = H.Session.working(session.token, "desktop")

          report_ordinary_attempts()

          flunk(
            "Missing editor claim, coverage #{inspect(Map.take(view, [:units, :collecting, :measured_through, :interpreted_through]))}"
          )
      end
    end

    @tag :live
    test "signed editor relay indexes a fresh document through the automatic reader" do
      editor = %{"id" => H.id(), "uri" => "file:///synthetic/export-notes.txt"}
      config = retained_config(editors: [{editor, []}])
      {_host, session} = start_paired_host(config, :editor)
      note = "Reconcile the atlasbatch export before retrying."
      send_editor_note(config, editor, note)

      assert {:ok, %{entries: [%{bytes: ^note}]}} =
               H.Session.answer(session.token, "desktop", "atlasbatch")

      stop_host()
    end

    defp send_editor_note(config, editor, note) do
      local = config.dir |> Path.dirname() |> Path.dirname() |> Path.expand() |> to_charlist()

      port =
        Port.open(
          {:spawn_executable, config.helper},
          [
            :binary,
            :exit_status,
            {:args, ["--jarvis-editor-relay", editor["id"]]},
            {:env, [{~c"LOCALAPPDATA", local}]}
          ]
        )

      send_lsp(port, %{
        method: "initialize",
        id: 1,
        params: %{processId: nil, rootUri: nil, capabilities: %{}}
      })

      assert %{
               "id" => 1,
               "result" => %{"capabilities" => %{"textDocumentSync" => %{"change" => 1}}}
             } =
               lsp_reply(port, editor["id"], "")

      send_lsp(port, %{method: "initialized", params: %{}})

      send_lsp(port, %{
        method: "textDocument/didOpen",
        params: %{
          textDocument: %{
            uri: editor["uri"],
            languageId: "plaintext",
            version: 1,
            text: note
          }
        }
      })

      send_lsp(port, %{method: "shutdown", id: 2})
      assert %{"id" => 2, "result" => nil} = lsp_reply(port, editor["id"], "")
      send_lsp(port, %{method: "exit"})
      assert_receive {^port, {:exit_status, 0}}, 5_000
    end

    defp send_lsp(port, message) do
      bytes = JSON.encode!(Map.put(message, :jsonrpc, "2.0"))
      assert Port.command(port, ["Content-Length: #{byte_size(bytes)}\r\n\r\n", bytes])
    end

    defp lsp_reply(port, id, acc) when byte_size(acc) < 4096 do
      receive do
        {^port, {:data, bytes}} ->
          data = acc <> bytes

          case :binary.split(data, "\r\n\r\n") do
            ["Content-Length: " <> len, body] ->
              if String.to_integer(len) == byte_size(body),
                do: JSON.decode!(body),
                else: lsp_reply(port, id, data)

            _ ->
              lsp_reply(port, id, data)
          end

        {^port, {:exit_status, code}} ->
          flunk("Editor relay exited with #{code}")
      after
        5_000 ->
          status = H.SourceManager.status()[{"desktop", id, "editor"}]
          flunk("No editor response. Reader status #{status}")
      end
    end

    defp withdraw_and_check(session, config, original, task, cut) do
      assert {:ok, preview} = H.Session.forget_preview(session.token, original)
      assert :ok = H.Session.forget_confirm(session.token, preview.id)
      stop_supervised!(H.Supervisor)
      stop_supervised!(Agent)
      {_host, fresh} = start_paired_host(config, :disarmed)

      assert {:error, :not_found} =
               H.Session.resume_task(
                 fresh.token,
                 "desktop",
                 task,
                 cut,
                 System.system_time(:microsecond)
               )

      assert {:ok, %{entries: hits}} = H.Session.answer(fresh.token, "desktop", "invoke")
      refute Enum.any?(hits, &(&1.id == original))
      assert length(hits) == 1
    end

    defp resume_task(session, task, cut \\ 9_223_372_036_854_775_807) do
      assert {:ok, view} =
               H.Session.resume_task(
                 session.token,
                 "desktop",
                 task,
                 cut,
                 System.system_time(:microsecond)
               )

      view
    end

    defp start_console do
      start_supervised!({Phoenix.PubSub, name: NookDesktop.PubSub})
      start_supervised!(NookDesktop.DashboardEndpoint)
    end

    defp link_editor_evidence(session, task) do
      start_console()
      view = resume_task(session, task)
      assert {:ok, %{entries: [entry]}} = H.Session.answer(session.token, "desktop", "atlasbatch")
      page = post_console(session, %{"action" => "exact_answer", "question" => "atlasbatch"})
      assert page =~ "Set this passage as the task resource"
      selected = task <> ":" <> view.revision
      assert page =~ selected
      passage = JSON.encode!([entry.id, entry.part, entry.extent])
      assert page =~ Phoenix.HTML.safe_to_string(Phoenix.HTML.html_escape(passage))

      post_console(session, %{
        "action" => "link_resource",
        "selected_task" => selected,
        "passage" => passage,
        "label" => "Export follow-up notes"
      })

      updated = resume_task(session, task)
      assert updated.revision != view.revision
      assert updated.guidance == :review_resource

      assert %{value: %{"basis" => "owner_declared"}, excerpts: [excerpt]} =
               Enum.find(updated.claims, &(&1.field == "resource"))

      assert {excerpt.id, excerpt.bytes, excerpt.extent} == {entry.id, entry.bytes, entry.extent}
      updated
    end

    defp console_page(session) do
      port = NookDesktop.DashboardEndpoint.config(:url)[:port]

      conn =
        Plug.Test.conn(:get, "http://127.0.0.1:#{port}/jarvis")
        |> H.Console.call([])

      assert conn.status == 200
      assert conn.resp_cookies["_nook_jarvis"].value == session.token
      conn.resp_body
    end

    defp post_console(session, params) do
      origin = "http://127.0.0.1:#{NookDesktop.DashboardEndpoint.config(:url)[:port]}"
      body = URI.encode_query(Map.put(params, "csrf", session.csrf))

      conn =
        Plug.Test.conn(:post, origin <> "/jarvis", body)
        |> Plug.Conn.put_req_header("origin", origin)
        |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
        |> Plug.Test.put_req_cookie("_nook_jarvis", session.token)
        |> H.Console.call([])

      assert conn.status == 200
      conn.resp_body
    end

    defp start_paired_host(config, mode \\ :armed) do
      parent = self()

      host =
        start_supervised!(
          {Agent,
           fn ->
             exe = Path.join(Path.dirname(config.helper), "jarvis-focus-check.exe")

             port =
               Port.open({:spawn_executable, exe}, [
                 :binary,
                 {:packet, 4},
                 {:args, ["--host", config.dir]},
                 :exit_status
               ])

             assert_receive {^port, {:data, "+"}}, 5000
             send(parent, :native_ready)
             port
           end}
        )

      assert_receive :native_ready
      assert "+" = native_command(host, Atom.to_string(mode))
      start_supervised!({H.Supervisor, config})

      if mode == :disarmed do
        assert H.Activity.pause() in [:ok, {:error, :persistence_pending}]
        await_host(fn -> match?(%{live: true, transport_paused: true}, H.Activity.status()) end)
      else
        await_host(fn -> match?(%{phase: :armed}, H.Activity.status()) end)
      end

      {:ok, session, _} = H.Session.open()
      {host, session}
    end

    defp native_command(host, input) do
      Agent.get(
        host,
        fn port ->
          Port.command(port, input)
          assert_receive {^port, {:data, reply}}, 5000
          reply
        end,
        6000
      )
    end

    defp await_host(condition, attempts \\ 100) do
      ready =
        Enum.any?(1..attempts, fn _ ->
          if condition.() do
            true
          else
            Process.sleep(50)
            false
          end
        end)

      unless ready, do: report_ordinary_attempts()
      assert ready
    end

    defp report_ordinary_attempts do
      snapshot = Jarvis.Diagnostics.snapshot(1024)

      events =
        snapshot
        |> Map.get("events", [])
        |> Enum.filter(
          &(&1["event"] in ~w(work_attempt discovery_progress inference_finished interpretation_started activity_lab))
        )
        |> Enum.take(-100)

      summary = Map.take(snapshot, ~w(available last_seq overwritten snapshot_gaps))
      IO.puts("Ordinary work trace: " <> JSON.encode!(Map.put(summary, "events", events)))
    end

    defp check_actions(config, receipts) do
      assert {:ok, p} = JournalProfile.open(config)

      assert {:ok, booted} = Journal.boot(p)
      saved = Map.put(booted, :read_mode, :saved)
      grants = config.live_grants
      query = fn g -> Journal.Query.answer(saved, "desktop", g, "invoke blocker queue") end
      assert {:ok, %{entries: []}} = query.(put_in(grants, [@measured, :saved_read], false))
      assert {:ok, %{entries: []}} = query.(put_in(grants, [@measured, :answer], false))
      assert {:ok, %{entries: entries}} = query.(grants)
      ordered = Enum.sort_by(entries, & &1.ord)
      ids = for %{dispositions: [%{status: :accepted, artifact: id}]} <- receipts, do: id
      assert Enum.map(ordered, & &1.id) == ids
      actions = Enum.map(ordered, &JSON.decode!(&1.bytes))

      assert Enum.map(actions, & &1["role"]) == ~w(invoke blocker invoke queue_ack)
      assert [_] = Enum.uniq_by(actions, &{&1["window"], &1["target"]})
      assert :ok = Database.close(p.db)
    end

    defp open_writer(config, lock) do
      assert {:ok, profile} = JournalProfile.open(config)

      profile =
        Map.put(profile, :available_bytes, fn -> H.ProfileLock.available(lock, config) end)

      assert {:ok, p} = Journal.boot(profile)
      assert {:ok, _} = Journal.arm(p)
      assert {:ok, %{generation: gen}} = Journal.handoff(p)
      {p, gen}
    end

    defp close_writer(p, gen) do
      assert {:ok, :ok} = Journal.disarm(p, %{p.stream => gen})
      assert :ok = Database.close(p.db)
    end

    defp commit_page(p, gen, page) do
      deadline = System.monotonic_time(:millisecond) + 5_000

      assert {:ok, receipt} =
               Journal.admit(
                 p,
                 gen,
                 page.first,
                 page.previous,
                 page.following,
                 page.items,
                 System.system_time(:microsecond),
                 deadline
               )

      receipt
    end

    defp native_reader(config) do
      exe = Path.join(Path.dirname(config.helper), "jarvis-focus-check.exe")

      port =
        Port.open({:spawn_executable, exe}, [
          :binary,
          {:packet, 4},
          {:args, ["--journal"]},
          :exit_status
        ])

      assert_receive {^port, {:data, boot}}, 5000

      exchange = fn _, input ->
        Port.command(port, input)
        assert_receive {^port, {:data, result}}, 12_000
        {:ok, result}
      end

      transport = %{
        helper: exe,
        key: String.duplicate("a", 64),
        session: String.duplicate("b", 32),
        exchange: exchange
      }

      source = Map.merge(config.sources[@measured], %{transport: transport, boot: boot, epoch: 7})
      assert {:ok, reader} = H.NativeSource.init(source, @measured, %{generation: 1})
      {reader, config.live_grants[@measured].capture}
    end

    defp read_native(reader, spec) do
      assert {:ok, bytes, ^reader} = H.NativeSource.next(reader, %{}, spec)
      assert {:ok, page} = H.RetainedPage.decode(bytes, @measured, spec)
      page
    end
  end

  defp add_gap(config, p) do
    assert {:ok, lock} = H.ProfileLock.open(config)

    try do
      profile = Map.put(p, :available_bytes, fn -> H.ProfileLock.available(lock, config) end)
      assert {:ok, profile} = Journal.boot(profile)
      assert {:ok, _} = Journal.arm(profile)
      assert {:ok, %{generation: gen}} = Journal.handoff(profile)

      gap = %Jarvis.Contracts.EvidenceIdentity.Gap{
        reason: "overflow",
        count: 6,
        start_us: nil,
        end_us: 50
      }

      deadline = System.monotonic_time(:millisecond) + 5_000
      assert {:ok, _} = Journal.admit(profile, gen, 1, nil, "next", [gap], 51, deadline)
      assert {:ok, :ok} = Journal.disarm(profile, %{profile.stream => gen})
    after
      H.ProfileLock.close(lock)
    end
  end

  @tag @profile_tags
  test "protected creation intent recovers before manifest publication" do
    config = fixture()
    root = config.dir
    guard = config.guard_dir
    assert {:ok, p} = JournalProfile.open(config)
    assert :ok = Database.close(p.db)
    assert {:ok, manifest_bytes} = H.PrivateFiles.read(config, root, "manifest")
    manifest = JSON.decode!(manifest_bytes)
    assert {:ok, guard_bytes} = H.PrivateFiles.read(config, guard, "guard")

    creating =
      JSON.decode!(guard_bytes)
      |> Map.merge(%{
        "phase" => "creating",
        "pending" => %{"snapshot" => manifest["snapshot"], "identity" => manifest["identity"]}
      })

    assert :ok = H.PrivateFiles.write(config, guard, "guard", JSON.encode!(creating))
    File.rm!(Path.join(root, "journal-profile.json"))
    assert {:ok, reopened} = JournalProfile.open(config)

    assert reopened.profile == p.profile and reopened.store == p.store and
             reopened.guard == p.guard

    assert :ok = Database.close(reopened.db)
  end
end
