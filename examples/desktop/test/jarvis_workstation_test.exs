defmodule NookDesktop.JarvisWorkstationTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Journal
  alias Jarvis.Journal.Database
  @id String.duplicate("a", 32)
  @env String.duplicate("b", 32)
  @key {"desktop", @id, "notepad"}
  @secret String.duplicate("c", 64)

  defp enrolled do
    H.ContinuousSources.enrollment(%{}, [
      %{
        "kind" => "notepad",
        "id" => @id,
        "binding" => @env,
        "target" => %{"application" => "notepad.exe", "environment" => "windows"}
      }
    ])
  end

  defp event do
    %{
      "id" => String.duplicate("d", 32),
      "occurred_us" => 20,
      "text" => "fixture unsaved revision",
      "fields" => %{
        "binding" => @id,
        "environment" => @env,
        "session" => "session-1",
        "resource" => "doc-1",
        "mechanism" => "uia-text",
        "coverage" => "complete",
        "operation" => "revision",
        "window" => "window-1",
        "document" => "doc-1",
        "revision" => "r1"
      }
    }
  end

  @tag :tmp_dir
  test "signed page crosses decoder and real journal; lost acknowledgement replays same original",
       %{tmp_dir: dir} do
    {[descriptor], grants, sources} = enrolled()
    spec = grants[@key].capture

    p =
      Map.merge(descriptor, %{
        profile: "p",
        store: "s",
        guard: "g",
        revision: 1,
        digest: :crypto.strong_rand_bytes(32),
        secret: :crypto.strong_rand_bytes(32),
        limits: Jarvis.Contracts.ProfileLimits.defaults(),
        available_bytes: fn -> {:ok, 4_294_967_296} end,
        db: nil
      })

    path = Path.join(dir, "journal.db")
    assert :ok = Database.create(path, p)
    on_exit(fn -> assert :ok = Database.seal(path) end)
    db = start_supervised!(%{id: Database, type: :supervisor, start: {Database, :open, [path]}})
    assert {:ok, p} = Journal.boot(%{p | db: db})
    assert {:ok, _} = Journal.arm(p)
    assert {:ok, cursor} = Journal.handoff(p)
    assert {:ok, bytes} = H.WorkstationPage.encode(@key, spec, cursor, event())
    assert {:ok, page} = H.RetainedPage.decode(bytes, @key, spec)
    assert {:ok, count} = Agent.start_link(fn -> 0 end)
    parent = self()

    exchange = fn key, request ->
      [body, proof] = :binary.split(request, "\n")
      assert H.Wire.mac(key, body) == proof
      ["JWS1", "H", binding, payload] = JSON.decode!(body)

      case List.last(binding) do
        "read" ->
          {:ok, H.ContinuousSource.signed_response(key, binding, "page", bytes)}

        "ack" ->
          assert payload["digest"] == Base.encode16(page.digest, case: :lower)
          send(parent, :ack_attempt)

          if Agent.get_and_update(count, &{&1, &1 + 1}) == 0,
            do: {:error, :timeout},
            else: {:ok, H.ContinuousSource.signed_response(key, binding, "committed")}
      end
    end

    source =
      Map.merge(sources[@key], %{
        boot: @id,
        epoch: 1,
        transport: %{key: @secret, session: @env, exchange: exchange}
      })

    assert {:ok, state} = H.ContinuousSource.init(source, @key, cursor)
    assert {:ok, ^bytes, state} = H.ContinuousSource.next(state, cursor, spec)
    refute_received :ack_attempt
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert {:ok, %{dispositions: [%{artifact: original}], next_seq: 2} = receipt} =
             Journal.admit(
               p,
               cursor.generation,
               page.first,
               page.previous,
               page.following,
               page.items,
               21,
               deadline
             )

    assert {:ok, _advanced} = Jarvis.Contracts.RetainedReceipt.advance(receipt, page, cursor)
    assert {:error, :ack_pending} = H.ContinuousSource.ack(state, page)
    assert_received :ack_attempt
    assert {:ok, ^bytes, state} = H.ContinuousSource.next(state, cursor, spec)

    assert {:ok, %{dispositions: [%{artifact: ^original}], next_seq: 2}} =
             Journal.admit(
               p,
               cursor.generation,
               page.first,
               page.previous,
               page.following,
               page.items,
               22,
               deadline
             )

    assert {:ok, _} = H.ContinuousSource.ack(state, page)
    assert_received :ack_attempt

    assert {:ok, %{records: [%{id: ^original, parts: parts}]}} =
             Journal.Corpus.page(p, "desktop", grants, %{
               from_us: 0,
               until_us: 100,
               cursor: nil,
               actor: @secret
             })

    assert Enum.any?(
             parts,
             &(&1.key == "text" and Base.decode64!(&1.bytes_base64) == event()["text"])
           )
  end

  @tag :tmp_dir
  test "guest inventory batch admits and replays exact evidence with a coverage gap", %{tmp_dir: dir} do
    key = {"desktop", @id, "ubuntu-files"}
    selection = %{
      "kind" => "ubuntu-files", "id" => @id, "binding" => @env,
      "target" => %{"environment" => "wsl", "distribution" => "fixture",
                    "root" => "/home/fixture/project"}
    }
    {[descriptor], grants, _} = H.ContinuousSources.enrollment(%{}, [selection])
    spec = grants[key].capture
    p = Map.merge(descriptor, %{
      profile: "p", store: "s", guard: "g", revision: 1,
      digest: :crypto.strong_rand_bytes(32), secret: :crypto.strong_rand_bytes(32),
      limits: Jarvis.Contracts.ProfileLimits.defaults(),
      available_bytes: fn -> {:ok, 4_294_967_296} end, db: nil
    })
    path = Path.join(dir, "guest.db")
    assert :ok = Database.create(path, p)
    on_exit(fn -> assert :ok = Database.seal(path) end)
    db = start_supervised!(%{id: Database, type: :supervisor, start: {Database, :open, [path]}})
    assert {:ok, p} = Journal.boot(%{p | db: db})
    assert {:ok, _} = Journal.arm(p)
    assert {:ok, cursor} = Journal.handoff(p)
    raw = %{"id" => String.duplicate("d", 32), "file_id" => "1-2", "path" => "a.txt",
            "operation" => "reconcile", "size" => 10, "occurred_us" => 20}
    state = %{selection: selection}
    assert {:error, :invalid_page} = H.GuestFiles.normalize([%{raw | "path" => "../escape"}], state, @env)
    assert {:error, :invalid_page} = H.GuestFiles.normalize([%{raw | "path" => "secret.txt"}], state, @env)
    assert spec.items == 32
    rows =
      for i <- 1..31 do
        %{raw | "id" => String.pad_leading(String.downcase(Integer.to_string(i, 16)), 32, "0"),
                "file_id" => "1-#{i}", "path" => "dir/#{i}.txt"}
      end

    assert {:ok, events} = H.GuestFiles.normalize([%{"gap" => "checkpoint"} | rows], state, @env)
    assert {:ok, bytes} = H.WorkstationPage.encode_many(key, spec, cursor, events, "source_utc")
    assert {:ok, page} = H.RetainedPage.decode(bytes, key, spec)
    assert page.last == page.first + 31
    assert {:error, :invalid_page} = H.WorkstationPage.encode_many(key, spec, cursor, events ++ [hd(events)], "source_utc")
    assert {:error, :invalid_page} = H.WorkstationPage.encode_many(key, spec, cursor, [], "source_utc")
    assert {:error, :invalid_page} = H.WorkstationPage.encode_many(key, spec, cursor, nil, "source_utc")
    assert {:error, :invalid_page} = H.WorkstationPage.encode_many(key, spec, cursor, events, "invalid")
    assert {:error, :invalid_page} = H.WorkstationPage.encode_many(key, %{spec | items: 4}, cursor, events, "source_utc")
    deadline = System.monotonic_time(:millisecond) + 5_000
    recorded = System.system_time(:microsecond)
    assert {:ok, receipt} = Journal.admit(p, cursor.generation, page.first, page.previous,
                                        page.following, page.items, recorded, deadline)
    assert {:ok, ^receipt} = Journal.admit(p, cursor.generation, page.first, page.previous,
                                         page.following, page.items, recorded + 1, deadline)
    assert {:ok, counts} = Journal.Query.collection(p, "desktop", grants)
    assert %{total: 31, recent: 31, gaps: %{"checkpoint" => 1}} = counts[key]
  end

  test "guest batch fits the protected page envelope and survives a replay" do
    key = {"desktop", @id, "ubuntu-files"}
    selection = %{
      "kind" => "ubuntu-files", "id" => @id, "binding" => String.duplicate("e", 64),
      "target" => %{"environment" => "wsl", "distribution" => "fixture",
                    "root" => "/home/fixture/project"}
    }
    {_, grants, _} = H.ContinuousSources.enrollment(%{}, [selection])
    spec = grants[key].capture
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    state = %{selection: selection}
    rows =
      for i <- 1..32 do
        %{"id" => String.pad_leading(String.downcase(Integer.to_string(i, 16)), 32, "0"),
          "file_id" => "1-#{i}", "path" => String.duplicate("p", 180) <> "/#{i}.txt",
          "operation" => "reconcile", "size" => 9_223_372_036_854_775_807,
          "occurred_us" => 1_797_540_000_000_000}
      end

    assert Enum.sum(Enum.map(rows, &(byte_size(JSON.encode!(&1)) + 1))) <= 12_288
    assert {:ok, events} = H.GuestFiles.normalize(rows, state, @env)
    assert {:ok, bytes} = H.WorkstationPage.encode_many(key, spec, cursor, events, "source_utc")
    token = %{"generation" => @env, "through" => 32}
    # The existing 64 KiB protected spool limit is stricter than the wire
    # limit after base64 encoding. Exercise this actual envelope shape.
    sealed = JSON.encode!(%{"version" => 2, "scope" => String.duplicate("f", 64),
                            "page" => Base.encode64(bytes), "upstream" => token})
    assert byte_size(sealed) <= 65_536
    assert {:ok, %{items: items}} = H.RetainedPage.decode(bytes, key, spec)
    assert length(items) == 32
    assert {:ok, ^bytes} = H.WorkstationPage.encode_many(key, spec, cursor, events, "source_utc")
    # Long Unicode rename paths must also fit; they are delivered singly
    # when the guest's conservative byte budget would be exceeded.
    label = Enum.join(List.duplicate(String.duplicate("é", 100), 10), "/")
    previous = Enum.join(List.duplicate(String.duplicate("ñ", 100), 10), "/")
    rename = hd(rows) |> Map.merge(%{"operation" => "rename", "path" => label, "previous_path" => previous})
    assert {:ok, events} = H.GuestFiles.normalize([rename], state, @env)
    assert {:ok, bytes} = H.WorkstationPage.encode_many(key, spec, cursor, events, "source_utc")
    assert byte_size(Base.encode64(bytes)) < 65_000
  end

  test "guest health accepts large inventories and controlled capacity reasons" do
    key = {"desktop", @id, "ubuntu-files"}
    state = %{workers: %{key => %{pid: self()}}, guest_health: %{}}
    sample = %{"version" => 1, "state" => "degraded", "pending" => 49_999,
               "inventory" => 80_000, "last_scan_us" => nil, "issue" => "queue_pressure"}
    assert {:noreply, next} = H.SourceManager.handle_info({:guest_status, self(), key, sample}, state)
    assert %{state: "degraded", inventory: 80_000, pending: 49_999, issue: "queue_pressure"} = next.guest_health[key]
    assert {:noreply, rejected} = H.SourceManager.handle_info(
      {:guest_status, self(), key, %{sample | "inventory" => 200_001}}, state)
    assert %{state: "unavailable"} = rejected.guest_health[key]
  end

  test "a different source binding and unsigned or stale signed response cannot be admitted" do
    {_, grants, _} = enrolled()
    spec = grants[@key].capture
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert {:ok, _} = H.WorkstationPage.encode(@key, spec, cursor, event())

    assert {:error, :invalid_page} =
             H.WorkstationPage.encode(
               @key,
               spec,
               cursor,
               put_in(event(), ["fields", "binding"], "other")
             )

    binding = [@env, @id, 1, Tuple.to_list(@key), "nonce", "read"]
    raw = H.ContinuousSource.signed_response(@secret, binding, "empty")
    assert {:ok, "empty", ""} = H.ContinuousSource.response(@secret, binding, raw)
    assert {:error, _} = H.ContinuousSource.response(@secret, List.replace_at(binding, 2, 2), raw)
    assert {:error, _} = H.ContinuousSource.response(@secret, binding, "{}")
  end

  test "git porcelain probe retains state, not filenames" do
    status =
      "# branch.oid " <>
        String.duplicate("a", 40) <>
        <<0>> <> "# branch.head main" <> <<0>> <> "1 fixture path" <> <<0>>

    assert {:ok, %{"head" => _, "branch" => "main", "dirty" => true} = fields} =
             H.WorkstationGit.parse_status(status)

    assert Map.keys(fields) |> Enum.sort() == ~w(branch dirty head)
  end

  test "Windows project grants match descendants but reject siblings and ambiguous paths" do
    root = "C:/Users/Home/projects"
    assert H.WorkstationPublisher.powershell_scope?(root, "c:/users/home/projects")
    assert H.WorkstationPublisher.powershell_scope?(root, "C:/Users/Home/projects/repo/src")
    for path <- ["C:/Users/Home/projects-other", "C:/Users/Home/projects/../private",
                 "C:/Users/Home/projects/repo:stream", "C:/Users/Home/projects/foo.",
                 "C:/Users/Home/projects//repo", "D:/Users/Home/projects", "repo"] do
      refute H.WorkstationPublisher.powershell_scope?(root, path)
    end
  end

  test "paged metadata crosses 512 files; only a completed scan emits removals" do
    selection = %{"kind" => "windows-files", "id" => @id, "binding" => @env,
      "target" => %{"root" => "C:/fixture", "environment" => "windows"}}
    {:ok, initial} = H.WorkstationFiles.init(selection, %{helper: "C:/fixture/menu-nook.exe"})
    {:ok, %{"gap" => "source_restart"}, initial} = H.WorkstationFiles.next(initial)
    {[_], grants, _} = H.ContinuousSources.enrollment([selection])
    key = {"desktop", @id, "windows-files"}
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert grants[key].capture.items == 32

    spec = grants[key].capture
    {state, cursor} =
      1..1025
      |> Enum.chunk_every(32)
      |> Enum.reduce({initial, cursor}, fn page, {state, cursor} ->
        rows = Enum.map(page, fn n -> ["dir/#{n}.txt", "file-#{n}", "stamp", nil] end)
        {:idle, state} = H.WorkstationFiles.accept_metadata(state, rows, false)
        # Native rows and Journal observations have independent byte budgets.
        # Drain every local batch before accepting another native page.
        {events, state, cursor} = drain_metadata_batches(state, key, spec, cursor, [])
        assert Enum.map(events, & &1["fields"]["path"]) == Enum.map(rows, &hd/1)
        assert Enum.all?(events, &(&1["fields"]["operation"] == "reconcile"))
        {state, cursor}
      end)

    assert map_size(state.previous) == 1025
    assert cursor.next_seq == 1026
    # A duplicate page is a coverage gap, not proof of absence.
    {:idle, failed} = H.WorkstationFiles.accept_metadata(state, [["dir/1.txt", "file-1", "stamp", nil]], false)
    assert failed.pending == [%{"gap" => "incomplete"}]
    assert map_size(failed.previous) == 1025
    {[%{"gap" => "incomplete"}], failed, cursor} =
      drain_metadata_batches(failed, key, spec, cursor, [])

    {:idle, complete} = H.WorkstationFiles.accept_metadata(failed, [["renamed.txt", "file-1", "stamp", nil]], true)
    {[renamed], complete, cursor} = drain_metadata_batches(complete, key, spec, cursor, [])
    assert renamed["fields"]["operation"] == "rename"
    assert renamed["fields"]["previous_path"] == "dir/1.txt"
    {:idle, complete} = H.WorkstationFiles.next(complete)
    assert map_size(complete.previous) == 1
    assert length(complete.pending) + length(complete.removals) == 1024

    {removed, complete, cursor} =
      Enum.reduce(1..32, {[], complete, cursor}, fn _, {removed, state, cursor} ->
        assert length(state.pending) in 1..32
        {events, state, cursor} = drain_metadata_batches(state, key, spec, cursor, [])
        assert Enum.all?(events, &(&1["fields"]["operation"] == "remove"))
        paths = Enum.map(events, & &1["fields"]["path"])
        state =
          if state.removals != [] do
            {:idle, next} = H.WorkstationFiles.next(state)
            next
          else
            state
          end
        {paths ++ removed, state, cursor}
      end)

    assert Enum.sort(removed) == Enum.sort(Enum.map(2..1025, &"dir/#{&1}.txt"))
    assert complete.pending == []
    assert complete.removals == []
    assert cursor.next_seq == 2052
  end

  defp drain_metadata_batches(%{pending: []} = state, _key, _spec, cursor, acc),
    do: {Enum.reverse(acc), state, cursor}

  defp drain_metadata_batches(state, key, spec, cursor, acc) do
    {:local_batch, events, next} = H.WorkstationFiles.next_batch(state)
    assert length(events) in 1..32
    assert length(next.pending) == length(state.pending) - length(events)
    assert Enum.sum(Enum.map(events, &byte_size(JSON.encode!(&1)))) <= 12_288
    assert {:ok, bytes} = H.WorkstationPage.encode_many(key, spec, cursor, events, "observed_by_host")
    assert {:ok, page} = H.RetainedPage.decode(bytes, key, spec)
    assert page.first == cursor.next_seq
    assert page.last == cursor.next_seq + length(events) - 1
    assert page.previous == cursor.checkpoint
    assert length(page.items) == length(events)
    advanced = %{cursor | next_seq: page.last + 1, checkpoint: page.following}
    drain_metadata_batches(next, key, spec, advanced, Enum.reverse(events, acc))
  end

  @tag :tmp_dir
  test "Linux metadata requires exact independent collector consent", %{tmp_dir: dir} do
    selection = %{"kind" => "ubuntu-files", "id" => @id, "binding" => @env,
      "target" => %{"root" => "/home/fixture/project", "environment" => "wsl", "distribution" => "fixture"}}
    assert H.GuestFiles.mode(selection, %{dir: dir}) == :unavailable
    refute H.WorkstationTarget.valid?("ubuntu-files", Map.put(selection["target"], "watch", true))
    File.write!(Path.join(dir, "guest-collection.json"), JSON.encode!(%{"version" => 1, "sources" => [selection]}))
    assert H.GuestFiles.mode(selection, %{dir: dir}) == :independent
    assert H.GuestFiles.mode(put_in(selection["target"]["root"], "/home/fixture/other"), %{dir: dir}) == :unavailable
  end

  @tag :live
  @tag :workstation_live
  @tag :tmp_dir
  test "scoped files", %{
    tmp_dir: dir
  } do
    root = Path.expand(dir)
    helper = System.fetch_env!("NOOK_TEST_HELPER")
    git = System.find_executable("git")
    {_, 0} = System.cmd(git, ["init", "-q", root])
    File.write!(Path.join(root, "note.txt"), "exact original")
    File.write!(Path.join(root, ".env"), "excluded")

    for kind <- ~w(git windows-files file-revisions) do
      selection = %{
        "kind" => kind,
        "id" => @id,
        "binding" => @env,
        "target" => %{"environment" => "windows", "root" => root}
      }

      {[_], grants, sources} =
        H.ContinuousSources.enrollment(%{helper: helper, git: git, dir: root}, [selection])

      key = {"desktop", @id, kind}
      cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
      source = Map.merge(sources[key], %{boot: @env, epoch: 1})
      assert {:ok, %{local: state}} = H.ContinuousSource.init(source, key, cursor)
      assert {:ok, %{"gap" => "source_restart"}, producer} = state.module.next(state.producer)
      {event, producer} =
        if kind == "windows-files" do
          Enum.reduce_while(1..30, producer, fn _, p ->
            case state.module.next(p) do
              {:idle, p} -> {:cont, p}
              {:ok, event, p} -> {:halt, {event, p}}
            end
          end)
        else
          {:ok, event, p} = state.module.next(producer)
          {event, p}
        end
      assert %{"fields" => fields} = event
      assert {:ok, _} = H.WorkstationPage.encode(key, grants[key].capture, cursor, event)

      if kind == "git",
        do: assert(fields["operation"] == "status"),
        else: assert(fields["path"] == "note.txt")

      if kind == "file-revisions", do: assert(event["text"] == "exact original")
      assert {:idle, _} = state.module.next(producer)
    end
  end

  @tag :live
  @tag :workstation_live
  @tag :tmp_dir
  test "Git replay", %{tmp_dir: dir} do
    root = Path.expand(dir)
    profile = Path.join(root, "private")
    File.mkdir!(profile)

    {_, 0} =
      System.cmd("icacls", [
        profile,
        "/inheritance:r",
        "/grant:r",
        String.trim(elem(System.cmd("whoami", []), 0)) <> ":(OI)(CI)F"
      ])

    File.mkdir!(Path.join(profile, "delivery"))
    git = System.find_executable("git")
    {_, 0} = System.cmd(git, ["init", "-q", root])
    config = %{helper: System.fetch_env!("NOOK_TEST_HELPER"), git: git, dir: profile}

    selection = %{
      "kind" => "git",
      "id" => @id,
      "binding" => @env,
      "target" => %{"environment" => "windows", "root" => root}
    }

    shell = %{selection | "kind" => "powershell", "id" => @env}
    {[d, extra], grants, sources} = H.ContinuousSources.enrollment(config, [selection, shell])
    d = Map.put(d, :additional_streams, [extra])
    key = d.stream

    p =
      Map.merge(d, %{
        profile: "p",
        store: "s",
        guard: "g",
        revision: 1,
        digest: :crypto.strong_rand_bytes(32),
        secret: :crypto.strong_rand_bytes(32),
        limits: Jarvis.Contracts.ProfileLimits.defaults(),
        available_bytes: fn -> {:ok, 4_294_967_296} end,
        db: nil
      })

    path = Path.join(profile, "journal.db")
    assert :ok = Database.create(path, p)
    on_exit(fn -> assert :ok = Database.seal(path) end)
    db = start_supervised!(%{id: Database, type: :supervisor, start: {Database, :open, [path]}})

    [session, manager, native] =
      for _ <- 1..3,
          do: start_supervised!(Supervisor.child_spec({Agent, fn -> nil end}, id: make_ref()))

    cap = :crypto.strong_rand_bytes(32)

    gate =
      start_supervised!(
        {Jarvis.ProfileGate,
         %{owner: self(), capability: cap, journal: %{p | db: db}, grants: grants}}
      )

    :ok = Jarvis.register_host(gate, cap, session, manager, native)
    control = fn frame -> Agent.get(native, fn _ -> Jarvis.native_state(gate, frame) end) end
    assert :confirm_arm = control.({:arming, @env, 1})
    assert :ok = control.({:confirmed, @env, 1})
    reader = self()

    {:ok, token} =
      Agent.get(manager, fn _ -> Jarvis.delegate_source(gate, reader, "desktop", @id, "git") end)

    {:ok, lease, cursor} = Jarvis.open_source(gate, token)
    source = Map.merge(sources[key], %{boot: @env, epoch: 1})
    {:ok, state} = H.ContinuousSource.init(source, key, cursor)
    spec = grants[key].capture

    worker = %{
      key: key,
      gate: gate,
      lease: lease,
      manager: reader,
      spec: spec,
      cursor: cursor,
      source: source,
      adapter_state: state
    }

    assert {:noreply, %{cursor: %{next_seq: 2}} = w} = H.SourceWorker.handle_info(:read, worker)
    {:ok, ticket} = Jarvis.reserve_page(gate, lease, spec)
    :ok = Jarvis.begin_read(gate, ticket)
    {:ok, bytes, _} = H.ContinuousSource.next(w.adapter_state, w.cursor, spec)
    {:ok, page} = H.RetainedPage.decode(bytes, key, spec)
    assert [%{fields: %{"operation" => "status"}}] = page.items

    {:ok, receipt} =
      Jarvis.admit(gate, ticket, page.first, page.previous, page.following, page.items)

    :ok = Jarvis.release_page(gate, ticket)
    {:ok, next} = Jarvis.Contracts.RetainedReceipt.advance(receipt, page, w.cursor)
    {:ok, restarted} = H.ContinuousSource.init(%{source | epoch: 2}, key, next)

    assert {:noreply, %{cursor: %{next_seq: 3}}} =
             H.SourceWorker.handle_info(:read, %{w | adapter_state: restarted, cursor: next})

    refute File.exists?(Path.join(profile, "delivery/workstation-" <> @id <> ".page"))

    {:ok, offer} =
      Agent.get(manager, fn _ ->
        Jarvis.delegate_source(gate, reader, "desktop", @env, "powershell")
      end)

    {:ok, shell_lease, start} = Jarvis.open_source(gate, offer)
    shell_source = Map.merge(sources[extra.stream], %{boot: @env, epoch: 1})
    {:ok, adapter} = H.ContinuousSource.init(shell_source, extra.stream, start)

    shell_worker = %{
      worker
      | lease: shell_lease,
        key: extra.stream,
        cursor: start,
        adapter_state: adapter,
        source: shell_source,
        spec: grants[extra.stream].capture
    }

    {:noreply, ready} = H.SourceWorker.handle_info(:read, shell_worker)
    publisher = Path.join(Path.dirname(config.helper), "jarvis-publisher.exe")

    task =
      Task.async(fn ->
        script = """
        $ErrorActionPreference='Stop'
        $WarningPreference='Stop'
        Import-Module $env:NOOK_RECORDER_MODULE
        Start-JarvisPublisher -Publisher $env:TEST_PUBLISHER -ProfileDirectory $env:TEST_PROFILE -Source '#{@env}'
        Invoke-JarvisObserved -Tool git -ArgumentList @('--version') | Out-Null
        Stop-JarvisShellObservation
        """

        System.cmd(
          "powershell.exe",
          ["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script],
          cd: root,
          env: [{"TEST_PUBLISHER", publisher}, {"TEST_PROFILE", profile}],
          stderr_to_stdout: true
        )
      end)

    final =
      Enum.reduce_while(1..60, ready, fn _, current ->
        Process.sleep(35)
        assert :ok = control.({:armed, @env, 1})
        assert {:noreply, next} = H.SourceWorker.handle_info(:read, current)
        if next.cursor.next_seq == 4, do: {:halt, next}, else: {:cont, next}
      end)

    assert {_, 0} = Task.await(task, 6000)
    assert final.cursor.next_seq == 4
    assert control.(:stop) in [:ok, {:error, :persistence_pending}]
    assert {:stop, :normal, _} = H.SourceWorker.handle_info(:read, w)
  end
end
