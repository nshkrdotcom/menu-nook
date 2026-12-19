defmodule NookDesktop.JarvisProfileCreationTest do
  use ExUnit.Case, async: true, group: :desktop_application
  alias NookDesktop.JarvisHost.JournalProfile
  alias Jarvis.Journal
  alias Jarvis.Journal.Database
  alias NookDesktop.JarvisHost, as: H

  @profile_tags [live: true]
  @moduletag reason: "Protected profile publication and restore require Windows ACLs and the signed NOOK_TEST_HELPER."
  unless match?({:win32, _}, :os.type()) do
    @moduletag skip: true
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

      # Port owners are stopped before on_exit, but Windows can still be
      # releasing native helper handles. Retry only bounded filesystem errors.
      remove_fixture!(dir, 50)
    end)

    guard = root <> ".guard"

    for path <- [root, guard] do
      File.mkdir!(path)

      {_, 0} = System.cmd("icacls", [path, "/inheritance:r", "/grant:r", System.fetch_env!("USERNAME") <> ":(OI)(CI)F"])
    end

    helper = System.fetch_env!("NOOK_TEST_HELPER")

    for name <- ~w(settings delivery backups) do
      path = Path.join(root, name)
      File.mkdir!(path)
    end

    profile = Path.join(root, "profile.json")
    File.write!(profile, "{}")

    JournalProfile.configured(
      %{dir: root, helper: helper, model: nil, models: [], structured_models: []},
      %{"continuous_sources" => [ %{"kind" => "windows-files", "id" => H.id(), "binding" => H.id(), "target" => %{"environment" => "windows", "root" => root}} ]}
    )
  end

  defp remove_fixture!(dir, attempts) do
    case File.rm_rf(dir) do
      {:ok, _} ->
        :ok

      {:error, reason, _path}
      when attempts > 0 and reason in [:eexist, :enotempty, :eacces, :eperm, :ebusy] ->
        Process.sleep(100)
        remove_fixture!(dir, attempts - 1)

      {:error, reason, path} ->
        raise File.Error, reason: reason, action: "remove test fixture", path: path
    end
  end

  @tag timeout: 30_000
  unless System.get_env("NOOK_TEST_HELPER") do
    @tag skip: true
  end
  test "invalid durable intent fences the real protected profile and denies maintenance" do
    config = paused_fixture()
    marker = Path.join(config.dir, "guest-collection.paused")
    File.write!(marker, "incomplete", [:sync])
    start_supervised!({H.Supervisor, config})

    assert %{phase: :closed, maintenance_ready: false, pause_intent: :invalid} = H.Collection.status()
    assert {:error, :pause_intent_failed} = H.Collection.pause()
    assert %{phase: :closed, maintenance_ready: false} = H.Collection.status()
    assert {:ok, session} = H.Session.open()
    assert {:error, :maintenance_unavailable} = H.Session.limits_review(session.token)

    # Only the malformed marker in this disposable test profile is removed.
    File.rm!(marker)
    assert :ok = H.Collection.pause()
    assert %{phase: :closed, maintenance_ready: true, pause_intent: :paused} = H.Collection.status()
    assert {:error, :unauthenticated} = H.Session.get(session.token)
    assert {:ok, next} = H.Session.open()
    assert {:ok, %{revision: 1}} = H.Session.limits_review(next.token)
  end

  @tag timeout: 30_000
  unless System.get_env("NOOK_TEST_HELPER") do
    @tag skip: true
  end
  test "protected OTLP ingress rejects permanent input, admits valid input and never ACKs after pause" do
    base = fixture()
    id = H.id()
    key = String.duplicate("a", 64)
    selection = %{
      "kind" => "windows-processes", "id" => id, "binding" => H.id(),
      "target" => %{"environment" => "windows", "account" => "TEST\\Owner",
        "sid" => "S-1-5-21-1-2-3-1001", "project_root" => "C:/projects"}
    }
    config = JournalProfile.configured(base, %{"continuous_sources" => [selection]})
    assert :ok = H.PrivateFiles.write(config, config.dir, "publication-" <> id,
      JSON.encode!(%{"id" => id, "kind" => "windows-processes", "key" => key}))
    start_supervised!({H.Supervisor, config})
    assert %{phase: :armed} = H.Collection.status()
    assert {:ok, worker} = H.SourceManager.process_worker(id)
    stream = {"desktop", id, "windows-processes"}
    max = H.NativeProcess.max_bytes()
    assert config.live_grants[stream].capture.wire == max

    request = fn body ->
      conn = Plug.Test.conn(:post, "http://127.0.0.1/jarvis/otlp/#{id}/v1/logs", body)
      %{conn | remote_ip: {127, 0, 0, 1}}
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("content-length", Integer.to_string(byte_size(body)))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> key)
      |> H.NativeProcessIngress.call([])
    end

    assert %{status: 400} = request.("{")
    assert %{status: 400} = request.(String.duplicate(" ", max))
    assert %{status: 413} = request.(String.duplicate(" ", max + 1))

    xml = """
    <Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System>
    <Provider Name='Microsoft-Windows-Sysmon'/><EventID>1</EventID><EventRecordID>101</EventRecordID>
    <TimeCreated SystemTime='2026-12-17T22:00:00.1234567Z'/><Channel>Microsoft-Windows-Sysmon/Operational</Channel><Computer>fixture</Computer>
    </System><EventData><Data Name='User'>test\\owner</Data><Data Name='Image'>C:/Tools/git.exe</Data>
    <Data Name='CurrentDirectory'>C:/projects/Repo</Data><Data Name='ProcessId'>42</Data>
    <Data Name='ProcessGuid'>{12345678-1234-1234-1234-123456789abc}</Data></EventData></Event>
    """
    packet = fn records ->
      JSON.encode!(%{"resourceLogs" => [%{"resource" => %{"attributes" => []},
        "scopeLogs" => [%{"logRecords" => Enum.map(records, &%{"body" => %{"stringValue" => &1}})}]}]})
    end
    second = xml |> String.replace("<EventRecordID>101", "<EventRecordID>102") |> String.replace("git.exe", "second.exe") |> String.replace("123456789abc", "123456789abd") |> String.replace("ProcessId'>42", "ProcessId'>43")
    third = xml |> String.replace("<EventRecordID>101", "<EventRecordID>103") |> String.replace("git.exe", "third.exe") |> String.replace("123456789abc", "123456789abe") |> String.replace("ProcessId'>42", "ProcessId'>44")
    malformed = xml |> String.replace("<EventRecordID>101", "<EventRecordID>104") |> String.replace("test\\owner", "private-invalid-account")
    body = packet.([xml, malformed, second])

    assert %{status: 200} = request.(body)
    assert {:ok, session} = H.Session.open()
    assert {:ok, %{^stream => %{total: 2, gaps: %{"incomplete" => 4}}}} = H.Session.collection(session.token, "desktop")
    bounds = %{from_us: 0, until_us: 1_800_000_000_000_000, cursor: nil}
    assert {:ok, %{gaps: gaps}} = H.Session.working(session.token, "desktop")
    gaps = Enum.filter(gaps, fn row -> Enum.at(row, 5) == "incomplete" end)
    assert length(gaps) == 4
    assert Enum.all?(gaps, fn [^id, "windows-processes", _, nil, nil, "incomplete", detail] -> JSON.decode!(detail) == %{"count" => nil}; _ -> false end)
    assert {:ok, %{records: originals}} = H.Session.corpus(session.token, "desktop", bounds)
    assert length(originals) == 2
    fields = for row <- originals, %{key: "fields", bytes_base64: data} <- row.parts do
      JSON.decode!(Base.decode64!(data))
    end
    assert Enum.sort(Enum.map(fields, & &1["executable"])) == ["git.exe", "second.exe"]
    refute JSON.encode!(fields) =~ "private-invalid-account"
    assert {:ok, %{entries: entries}} = H.Session.timeline(session.token, "desktop", bounds)
    assert length(entries) == 2
    assert {:error, :search_unavailable} = H.Session.answer(session.token, "desktop", "git")
    assert {:error, :search_unavailable} = H.Session.synthesize_answer(session.token, "desktop", "git")

    # The actual owner page uses the same live authorization, not a settings flag.
    start_supervised!({Phoenix.PubSub, name: NookDesktop.PubSub})
    start_supervised!({NookDesktop.DashboardEndpoint, server: false})
    port = NookDesktop.DashboardEndpoint.config(:url)[:port]
    conn = Plug.Test.conn(:get, "http://127.0.0.1:#{port}/jarvis")
    page = H.Console.call(%{conn | remote_ip: {127, 0, 0, 1}}, [])
    assert page.status == 200
    assert page.resp_body =~ "Indexed evidence search is not enabled under current enrollment"
    assert page.resp_body =~ "Recent processes"
    refute page.resp_body =~ ~s(name="action" value="exact_answer")
    refute page.resp_body =~ ~s(name="action" value="synthesize_answer")

    # A delivery retry reuses native identities, not delivery positions.
    assert %{status: 200} = request.(body)
    assert {:ok, %{^stream => %{total: 2, gaps: %{"incomplete" => 5}}}} = H.Session.collection(session.token, "desktop")
    assert %{status: 200} = request.(packet.([third]))
    assert {:ok, %{^stream => %{total: 3, gaps: %{"incomplete" => 5}}}} = H.Session.collection(session.token, "desktop")
    assert {:ok, ^worker} = H.SourceManager.process_worker(id)
    assert H.Collection.pause() in [:ok, {:error, :persistence_pending}]
    assert %{status: 503} = request.(body)
  end

  unless System.get_env("NOOK_TEST_HELPER") do
    @tag skip: true
  end
  test "the real Watchexec port closes on pressure and leaves one explicit overflow" do
    config = fixture()
    [{_, %{selection: selection}}] = Map.to_list(config.sources)
    assert {:ok, watch} = H.Watchexec.open(selection, config)
    port = watch.port

    try do
      assert :overflow = H.Watchexec.accept(watch, {:noeol, "oversized"})
      assert %{port: nil, pending: [%{"gap" => "overflow"}]} = H.Watchexec.overflow(watch)
      assert Port.info(port) == nil
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  @tag @profile_tags
  test "stopped settings confirmation is session-bound and reopens the selected revision" do
    config = paused_fixture()
    start_supervised!({H.SourceManager, config})
    owner = start_supervised!({H.ProfileOwner, config}, restart: :temporary)
    session = start_supervised!({H.Session, activity: self()})
    assert {:ok, first} = NookDesktop.ControlFixture.desktop(session)
    assert {:ok, review} = H.Session.limits_review(first.token)
    assert review.available > 0 and review.database > 0
    assert {:ok, second} = NookDesktop.ControlFixture.desktop(session)
    changed = %{review.limits | "metadata_bytes" => 536_870_912}
    assert {:error, :denied} = H.Session.limits_confirm(second.token, review.id, changed)
    assert {:ok, current} = H.Session.limits_review(second.token)
    ref = Process.monitor(owner)
    assert {:ok, :restart_required} = H.Session.limits_confirm(second.token, current.id, changed)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 10_000
    assert {:ok, %{revision: 2, limits: ^changed} = p} = JournalProfile.open(config)
    assert :ok = Database.close(p.db)
  end

  defp paused_fixture do
    config = fixture()
    File.write!(Path.join(config.dir, "guest-collection.paused"), "paused", [:sync])
    config
  end

  defp guest_fixture do
    config = fixture()
    selection = %{
      "kind" => "ubuntu-files",
      "id" => H.id(),
      "binding" => H.id(),
      "target" => %{"environment" => "wsl", "distribution" => "ubuntu-test", "root" => "/home/test/projects"}
    }
    settings = %{"continuous_sources" => [selection]}
    bytes = JSON.encode!(settings)
    for {name, contents} <- [
          {"profile.json", bytes},
          {"guest-collection.paused", "paused"}
        ] do
      path = Path.join(config.dir, name)
      File.write!(path, contents)
    end

    JournalProfile.configured(config, settings)
  end

  @tag @profile_tags
  test "fresh guest provisioning creates the Journal while collection is paused" do
    config = guest_fixture()
    assert H.CollectionControl.intent(config) == :paused
    assert {:ok, opened} = JournalProfile.open(config)
    assert :ok = Database.close(opened.db)
    assert H.CollectionControl.intent(config) == :paused
    assert {:ok, reopened} = JournalProfile.open(config)
    assert reopened.profile == opened.profile
    assert :ok = Database.close(reopened.db)
  end

  @tag @profile_tags
  test "the protected Journal checks actual database and operation file ACLs" do
    config = fixture()
    assert {:ok, opened} = JournalProfile.open(config)
    assert :ok = Database.close(opened.db)

    check = fn -> H.Process.run(config.helper, ["--profile-check", config.dir], timeout: 3_000) end
    assert {:ok, "OK"} = check.()
    active = Path.join(config.dir, "journal.sqlite3")

    for path <- [
          active,
          Path.join(config.dir, "journal.create-" <> H.id() <> ".sqlite3"),
          Path.join(config.dir, "journal-" <> H.id() <> ".sqlite3")
        ] do
      if path != active, do: File.cp!(active, path)
      assert {:ok, "OK"} = check.()

      try do
        assert {_, 0} = System.cmd("icacls", [path, "/grant:r", "*S-1-1-0:R"])
        assert {:error, _} = check.()

        if path == active do
          assert {:error, :recovery_required} = JournalProfile.open(config)
        end
      after
        assert {_, 0} = System.cmd("icacls", [path, "/remove:g", "*S-1-1-0"])
        if path != active, do: File.rm!(path)
      end
    end

    assert {:ok, "OK"} = check.()
    assert {:ok, reopened} = JournalProfile.open(config)
    assert reopened.profile == opened.profile
    assert :ok = Database.close(reopened.db)
  end

  @tag @profile_tags
  test "fresh guest provisioning still rejects unrelated profile entries" do
    config = guest_fixture()
    unexpected = Path.join(config.dir, "unexpected.txt")
    File.write!(unexpected, "fixture")
    assert {:error, :recovery_required} = JournalProfile.open(config)
    refute File.exists?(Path.join(config.guard_dir, "guard.json"))
    refute File.exists?(Path.join(config.dir, "journal.sqlite3"))
    File.rm!(unexpected)
    assert {:ok, opened} = JournalProfile.open(config)
    assert :ok = Database.close(opened.db)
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
    changed = %{p.limits | "metadata_bytes" => 805_306_368}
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
               | "metadata_bytes" => 1_073_741_824
             })

    assert :ok = Database.close(p.db)
    assert {:ok, %{revision: 2, limits: ^changed} = next} = JournalProfile.open(config)
    assert next.digest != p.digest
    assert {:ok, backup} = H.Backup.create(config, next)
    assert {:ok, preview} = H.Backup.preview(config, next, backup.id)
    assert {:ok, bytes} = H.PrivateFiles.read(config, config.guard_dir, "guard")

    assert {:ok, :restart_required} =
             H.Backup.stage(config, next, JSON.decode!(bytes), preview)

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
    config = paused_fixture()
    start_supervised!({H.SourceManager, config})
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
    assert {:error, :stale_preview} = H.Backup.stage(config, p, JSON.decode!(bytes), stale)

    assert {:ok, %{losses: [%{first: 1, last: 6}]} = preview} =
             H.Backup.preview(config, p, snapshot.id)

    assert preview.cut == preview.current_cut
    assert {:ok, :restart_required} = H.Backup.stage(config, p, JSON.decode!(bytes), preview)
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
      assert {:ok, _} = Journal.admit(profile, gen, 1, nil, "next", [gap], 51, deadline, false)
      assert {:ok, :ok} = Journal.disarm(profile, %{profile.stream => gen})
    after
      H.ProfileLock.close(lock)
    end
  end

  @tag @profile_tags
  test "protected creation intent recovers before manifest publication" do
    config = guest_fixture()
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
