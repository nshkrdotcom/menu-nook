defmodule NookDesktop.JarvisControlTest do
  # Boot the actual registered Desktop application tree exclusively within this VM.
  use ExUnit.Case, async: true, group: :desktop_application
  alias NookDesktop.JarvisHost, as: H
  alias NookDesktop.ControlFixture

  test "missing siblings leave registration pending without restarting the profile" do
    owner = start_supervised!({H.ProfileOwner, %{}})
    gate = H.ProfileOwner.instance()
    assert {:error, :denied} = H.ProfileOwner.bind()

    assert {:ok, true} =
             Task.async(fn ->
               Process.register(self(), H.Activity)
               assert :retry = H.ProfileOwner.bind()
               Process.alive?(owner) and H.ProfileOwner.instance() == gate
             end)
             |> Task.yield(1_000)

    status = %{state: "private", message: "private", log: ["private"], reason: "private"}

    for server <- [H.ProfileOwner, H.Session, H.SourceManager, Jarvis.ProfileGate] do
      assert server.format_status(status) == %{
               state: :redacted,
               message: :redacted,
               log: [],
               reason: :redacted
             }
    end
  end

  def journal_event(event, measurements, meta, pid) do
    send(pid, {event, measurements, meta})
  end

  @tag :tmp_dir
  test "editor receipts, replay and literal search use the selected journal", %{tmp_dir: dir} do
    parent = self()
    boot = H.id()
    stream = {"personal", "editor", "buffer"}

    spec = %{
      scope: "personal",
      locator: "doc",
      representation: "editor.text",
      wire: 4096,
      decoded: 8192,
      items: 2
    }

    grant = %{capture: spec, retain: true, extract: true, owner_display: true, reader: parent}

    rules =
      for purpose <- ~w(capture retain owner_display index extract) do
        %{
          "purpose" => purpose,
          "representation" => spec.representation,
          "locator" => spec.locator
        }
      end

    path = Path.join(dir, "journal.db")

    selected =
      JSON.encode!(%{
        "schema_version" => 1,
        "profile_id" => "p",
        "locator" => "doc",
        "stream" => Tuple.to_list(stream)
      })

    digest = :crypto.hash(:sha256, selected)

    journal = %{
      db: nil,
      profile: "p",
      limits: Jarvis.Contracts.ProfileLimits.defaults(),
      available_bytes: fn -> {:ok, 4_294_967_296} end,
      store: "s",
      guard: "g",
      digest: digest,
      stream: stream,
      adapter: "editor",
      representation: "editor.text",
      locator: "doc",
      secret: :crypto.strong_rand_bytes(32),
      rules: JSON.encode!(rules),
      policy_rev: 1,
      scope_epoch: 1,
      expiry_clock: fn _ -> {:ok, 0} end
    }

    :ok = Jarvis.Journal.Database.create(path, journal)

    db =
      start_supervised!(%{
        id: Jarvis.Journal.Database,
        type: :supervisor,
        start: {Jarvis.Journal.Database, :open, [path]}
      })

    journal = %{journal | db: db}
    on_exit(fn -> assert :ok = Jarvis.Journal.Database.seal(path) end)

    exchange = fn key, request ->
      ["J4", "H", host, seq, _, challenge, verb | _] = String.split(request, " ")

      tail =
        case verb do
          "hello" ->
            "1 arming"

          "card" ->
            "1 card " <> Enum.at(String.split(request, " "), 9) <> " accepted"

          "poll" ->
            send(parent, :editor_ready)
            "1 armed"

          "confirm_arm" ->
            "1 armed"
        end

      body = "J4 N #{host} #{seq} #{boot} #{challenge} #{ControlFixture.tail(verb, tail)}"
      {:ok, body <> " " <> H.Wire.mac(key, body) <> "\n"}
    end

    reader = fn name, 65_536 ->
      if name == Base.encode16(digest, case: :lower) <> ".json",
        do: {:ok, selected},
        else: :error
    end

    config = %{
      dir: dir,
      path: Path.join(dir, "jarvis.sqlite3"),
      helper: nil,
      model: nil,
      git: nil,
      exchange: exchange,
      live_grants: %{stream => grant},
      journal: journal,
      read_snapshot: reader
    }

    start_supervised!({H.Supervisor, config})
    assert_receive :editor_ready, 3_000
    {:ok, session, _} = H.Session.open()
    gate = H.ProfileOwner.instance()
    {:ok, source} = H.LiveSource.open(gate, stream)
    assert source.binding.next_seq == 1
    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        [[:jarvis, :admission, :stop], [:jarvis, :discovery_progress, :stop]],
        &__MODULE__.journal_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    fetch = fn ->
      {:ok,
       [
         %{
           buffer: "b",
           revision: "r1",
           domain: "d",
           position: 1,
           resource: "doc",
           occurred_us: 42,
           text: "timeout=3"
         },
         %{
           buffer: "b",
           revision: "r2",
           domain: "d",
           position: 2,
           resource: "doc",
           occurred_us: 43,
           text: "retry=2"
         }
       ]}
    end

    assert {:ok,
            %{
              dispositions: [
                %{status: :accepted, artifact: id},
                %{status: :accepted, artifact: other}
              ],
              end_seq: 2
            }} =
             H.EditorEvidence.read(source, spec, 1, nil, "cursor", fetch)

    assert_receive {[:jarvis, :admission, :stop], %{fresh_count: 2, next_seq: 3},
                    %{instance_id: instance, disposition: :committed}}

    assert_receive {[:jarvis, :discovery_progress, :stop], %{scanned: 2, wanted: 2},
                    %{instance_id: ^instance, disposition: :committed}},
                   5_000

    assert {:ok, %{measured_through: 2, measured: measured}} =
             H.Session.working(session.token, "personal")

    assert is_map(measured)
    {:ok, replacement} = H.LiveSource.open(gate, stream)
    assert replacement.binding.next_seq == 3

    assert {:error, _} =
             H.EditorEvidence.read(source, spec, 1, nil, "cursor", fn ->
               flunk("stale reader")
             end)

    assert {:ok, %{dispositions: [%{artifact: ^id}, %{artifact: ^other}], next_seq: 3}} =
             H.EditorEvidence.read(replacement, spec, 1, nil, "cursor", fetch)

    assert_receive {[:jarvis, :admission, :stop], %{fresh_count: 0, reused_count: 2},
                    %{instance_id: ^instance, disposition: :replayed}}

    assert {:ok, [%{id: ^id, text: "timeout=3"}]} = H.Session.history(session.token, "timeout")
    assert {:ok, []} = H.Session.history(session.token, "absent")
    assert {:error, _} = H.Session.history(session.token, "timeout*")
    assert {:error, _} = H.Session.history("wrong", "timeout")

    monitor = Process.monitor(gate)
    stop_supervised!(H.Supervisor)
    assert_received {:DOWN, ^monitor, :process, ^gate, :normal}
  end

  test "armed host publishes foreground changes without an owner question and clears them on stop" do
    parent = self()
    boot = H.id()
    dir = Path.join(System.tmp_dir!(), H.id())
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    base = %{dir: dir, path: Path.join(dir, "jarvis.sqlite3"), helper: nil, model: nil, git: nil}
    live = {"desktop", "native", "live"}
    profile = H.JournalProfile.configured(base, %{})

    exchange = native_exchange(boot, parent)

    config =
      Map.merge(base, %{
        exchange: exchange,
        live_grants: Map.take(profile.live_grants, [live]),
        sources: Map.take(profile.sources, [live])
      })

    start_supervised!({H.Supervisor, config})
    assert_receive {:focus_request, "1", worker}, 3000
    assert {:ok, session, _} = H.Session.open()
    a = H.id()
    b = H.id()
    send(worker, {:observation, a, "focus", nil})
    assert_receive {:focus_request, "2", ^worker}, 1500

    assert {:ok,
            [%{measured: %{window: ^a, role: :focus, observed_us: 123}, relation: :unresolved}]} =
             H.Session.activity(session.token)

    send(worker, {:observation, a, "focus", nil})
    assert_receive {:focus_request, "2", ^worker}, 1500
    send(worker, {:observation, b, "focus", nil})
    assert_receive {:focus_request, "3", ^worker}, 1500

    assert {:ok, [%{measured: %{window: ^b, recent: [%{window: ^a}, %{window: ^b}]}}]} =
             H.Session.activity(session.token)

    target = H.id()
    send(worker, {:observation, b, "invoke", target})
    assert_receive {:focus_request, "4", ^worker}, 1500
    send(worker, {:observation, b, "invoke", target})
    assert_receive {:focus_request, "5", ^worker}, 1500

    assert {:ok,
            [
              %{
                measured: %{window: ^b, role: :invoke, recent: [_, _, %{ref: "f3"}, %{ref: "f4"}]},
                relation: :unresolved,
                completion: :unknown
              }
            ]} = H.Session.activity(session.token)

    send(worker, {:observation, b, "blocker", target})
    assert_receive {:focus_request, "6", ^worker}, 1500
    send(worker, {:observation, b, "invoke", target})
    assert_receive {:focus_request, "7", ^worker}, 1500

    assert {:ok, [%{relation: :retry, refs: ~w(f4 f5 f6), completion: :unknown}]} =
             H.Session.activity(session.token)

    send(worker, {:observation, b, "queue_ack", target})
    assert_receive {:focus_request, "8", ^worker}, 1500

    assert {:ok, [%{relation: :queued, refs: ~w(f6 f7), completion: :unknown}]} =
             H.Session.activity(session.token)

    # The sampled foreground can race the notification. Consuming the
    # notification must advance the cursor and end the previous action.
    send(worker, {:observation, b, "focus", nil})
    assert_receive {:focus_request, "8", ^worker}, 1500
    send(worker, {:observation, b, "transition", nil})
    assert_receive {:focus_request, "9", ^worker}, 1500

    assert {:ok, [%{measured: %{role: :focus, window: ^b}, relation: :unresolved}]} =
             H.Session.activity(session.token)

    assert :ok = H.Activity.pause()
    assert {:error, _} = H.Session.activity(session.token)
  end

  test "registered source waits for the exact arm reply and a paused view cannot disclose" do
    parent = self()
    boot = H.id()
    stream = {"personal", "fixture", "activity"}

    spec = %{
      scope: "personal",
      locator: "window",
      representation: "activity.events",
      wire: 4096,
      decoded: 8192,
      items: 8
    }

    grant = %{capture: spec, live_apply: true, owner_display: true, reader: parent}

    exchange = fn key, request ->
      ["J4", "H", host, seq, _, challenge, verb | _] = String.split(request, " ")

      tail =
        case verb do
          "hello" ->
            "7 arming"

          "confirm_arm" ->
            send(parent, {:holding, self()})

            receive do
              :confirm -> "7 armed"
            after
              2_000 -> raise "confirmation timeout"
            end

          "poll" ->
            send(parent, :confirmed)
            "7 armed"

          "disarm" ->
            "8 disarmed"

          "card" ->
            revision = Enum.at(String.split(request, " "), 9)
            "7 card #{revision} accepted"
        end

      body = "J4 N #{host} #{seq} #{boot} #{challenge} #{ControlFixture.tail(verb, tail)}"
      {:ok, body <> " " <> H.Wire.mac(key, body) <> "\n"}
    end

    dir = Path.join(System.tmp_dir!(), H.id())
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    config = %{
      dir: dir,
      path: Path.join(dir, "jarvis.sqlite3"),
      helper: nil,
      model: nil,
      git: nil,
      exchange: exchange,
      live_grants: %{stream => grant}
    }

    start_supervised!({H.Supervisor, config})
    assert_receive {:holding, native}, 3_000
    gate = H.ProfileOwner.instance()
    assert %{phase: :arming} = Jarvis.gate_health(gate)
    assert {:error, :denied} = H.LiveSource.open(gate, stream)
    assert {:error, :denied} = Jarvis.native_state(gate, {:confirmed, boot, 7})
    refute_received :opened
    send(native, :confirm)
    assert_receive :confirmed, 2_000
    assert {:ok, session, _} = H.Session.open()
    assert {:ok, source} = H.LiveSource.open(gate, stream)

    assert {:ok, ticket} = Jarvis.reserve_page(gate, source.lease, spec)
    assert :ok = Jarvis.begin_read(gate, ticket)

    assert H.Console.intake_summary(Jarvis.gate_health(gate)) ==
             "Pages held 1 · Wire bytes 4096 · Decoded bytes 8192 · Waiting 0 · storage idle"

    improper = [%{context: {"personal", "window", nil}} | :invalid]
    assert {:error, :denied} = Jarvis.observe_live(gate, ticket, 1, %{events: improper})
    Jarvis.release_page(gate, ticket)
    assert %{phase: :armed} = Jarvis.gate_health(gate)

    read = fn %{boot: ^boot, epoch: 7, next_seq: 1} ->
      send(parent, :opened)

      rows =
        for {id, role} <- [{"a", "invoke"}, {"b", "blocker"}, {"c", "invoke"}] do
          %{ref: id, role: role, occurrence: id, target: "export", observed_us: 42}
        end

      {:ok,
       JSON.encode!(%{
         boot: boot,
         epoch: 7,
         window: "window",
         events: rows,
         first_seq: 1
       })}
    end

    assert {:error, _} = H.LiveSource.read(source, %{spec | locator: "other"}, read)

    assert {:ok,
            %{handle: handle, status: :volatile, first_seq: 1, end_seq: 3, next_seq: 4} =
              receipt} = H.LiveSource.read(source, spec, read)

    assert_received :opened
    refute_received :opened
    assert {:ok, ^receipt} = H.LiveSource.read(source, spec, read)
    assert_received :opened

    assert {:ok, %{relation: :retry, completion: :unknown}} =
             H.Session.view(session.token, handle)

    assert :ok = H.Activity.pause()
    assert {:error, _} = H.Session.view(session.token, handle)
    assert {:error, _} = H.LiveSource.read(source, spec, read)
    refute_received :opened
  end

  @tag :live
  @tag :workstation_live
  @tag :tmp_dir
  test "file worker", %{tmp_dir: dir} do
    profile = Path.join(Path.expand(dir), "store")
    root = Path.join(Path.expand(dir), "project")
    File.mkdir!(root)
    File.write!(Path.join(root, "note.txt"), "selected original")
    File.mkdir!(profile)

    {_, 0} =
      System.cmd("icacls", [
        profile,
        "/inheritance:r",
        "/grant:r",
        String.trim(elem(System.cmd("whoami", []), 0)) <> ":(OI)(CI)F"
      ])

    File.mkdir!(Path.join(profile, "delivery"))
    config = %{dir: profile, helper: System.fetch_env!("NOOK_TEST_HELPER")}
    id = H.id()

    selection = %{
      "id" => id,
      "binding" => H.id(),
      "kind" => "file-revisions",
      "target" => %{"environment" => "windows", "root" => root}
    }

    runs = %{selection | "kind" => "runs", "id" => H.id()}
    site = "https://example.org"

    nav = %{
      selection
      | "kind" => "chrome-navigation",
        "id" => H.id(),
        "target" => %{"origin" => site, "environment" => "windows"}
    }

    {[d | extra], grants, sources} =
      H.ContinuousSources.enrollment(config, [selection, runs, nav])

    d = Map.put(d, :additional_streams, extra)

    selected =
      JSON.encode!(%{
        "schema_version" => 1,
        "profile_id" => "p",
        "locator" => id,
        "stream" => Tuple.to_list(d.stream)
      })

    path = Path.join(profile, "journal.db")

    p =
      Map.merge(d, %{
        profile: "p",
        store: "s",
        guard: "g",
        revision: 1,
        digest: :crypto.hash(:sha256, selected),
        secret: :crypto.strong_rand_bytes(32),
        limits: Jarvis.Contracts.ProfileLimits.defaults(),
        available_bytes: fn -> {:ok, 4_294_967_296} end,
        db: nil
      })

    :ok = Jarvis.Journal.Database.create(path, p)

    db =
      start_supervised!(%{
        id: Jarvis.Journal.Database,
        type: :supervisor,
        start: {Jarvis.Journal.Database, :open, [path]}
      })

    on_exit(fn -> assert :ok = Jarvis.Journal.Database.seal(path) end)

    host = %{
      dir: profile,
      path: path,
      helper: nil,
      git: nil,
      model: nil,
      exchange: native_exchange(H.id(), self()),
      journal: %{p | db: db},
      live_grants: grants,
      sources: sources,
      read_snapshot: fn _, _ -> {:ok, selected} end
    }

    start_supervised!({H.Supervisor, host})

    assert Enum.any?(1..60, fn _ ->
             Process.sleep(50)
             H.SourceManager.status()[d.stream] in [:committed, :idle]
           end)

    {:ok, session, _} = H.Session.open()
    request = %{from_us: 0, until_us: System.system_time(:microsecond) + 8_000_000, cursor: nil}
    read = fn -> H.Session.corpus(session.token, "desktop", request) end

    original =
      Enum.find_value(1..70, fn _ ->
        Process.sleep(60)

        case read.() do
          {:ok, %{records: [record]}} -> record
          _ -> nil
        end
      end)

    assert original
    assert [%{bytes_base64: b64}] = Enum.filter(original.parts, &(&1.key == "text"))
    assert Base.decode64!(b64) == "selected original"
    assert {:error, _} = H.Session.corpus(H.id(), "desktop", request)
    publisher = Path.join(Path.dirname(config.helper), "jarvis-publisher.exe")
    File.write!(Path.join(root, "demo.js"), "require('node:test')('works', () => {});")

    script = """
    $ErrorActionPreference='Stop'
    $WarningPreference='Stop'
    $session = [guid]::NewGuid().ToString('N')
    $run = [guid]::NewGuid().ToString('N')
    function Publish-Run($data) {
        $packet = @{session=$session;scope=$PWD.ProviderPath;data=$data} | ConvertTo-Json -Compress
        $OutputEncoding = [Text.UTF8Encoding]::new($false)
        $packet | & $env:TEST_PUBLISHER publish $env:TEST_PROFILE '#{runs["id"]}'
        if ($LASTEXITCODE) { throw 'Run report rejected' }
    }
    Publish-Run @{operation='start';run=$run;tool='node'}
    & node.exe --test demo.js
    $code = $LASTEXITCODE
    Publish-Run @{operation='result';run=$run;tool='node';exit_code=$code}
    exit $code
    """

    assert {_, 0} =
             System.cmd(
               "powershell.exe",
               ["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script],
               cd: root,
               env: [{"TEST_PUBLISHER", publisher}, {"TEST_PROFILE", profile}],
               stderr_to_stdout: true
             )

    exe = Path.join(profile, "publisher.exe")
    File.cp!(publisher, exe)
    extension = "chrome-extension://" <> String.duplicate("a", 32) <> "/"

    File.write!(
      exe <> ".json",
      JSON.encode!(%{profile: profile, extension: extension, sources: %{navigation: nav["id"]}})
    )

    port = Port.open({:spawn_executable, exe}, [:binary, :hide, :exit_status, args: [extension]])

    submit = fn msg ->
      bytes = JSON.encode!(msg)
      Port.command(port, <<byte_size(bytes)::little-32, bytes::binary>>)
    end

    submit.(%{type: "request-enrollment", origin: site, tab: "1"})
    assert_receive {^port, {:data, <<size::little-32, first::binary>>}}, 5000

    rest =
      if byte_size(first) < size do
        assert_receive {^port, {:data, chunk}}, 2000
        chunk
      else
        ""
      end

    assert %{"type" => "approved"} = JSON.decode!(first <> rest)

    submit.(%{
      type: "navigation",
      tab: "1",
      document: H.id(),
      operation: "activate",
      url: site <> "/demo"
    })

    assert Enum.any?(1..60, fn _ ->
             Process.sleep(50)
             {:ok, %{records: rows}} = read.()

             Enum.count(rows, &(&1.representation == "runner.events")) == 2 and
               Enum.any?(rows, &(&1.representation == "browser.navigation"))
           end)

    Port.close(port)
    assert H.Activity.pause() in [:ok, {:error, :persistence_pending}]
    File.write!(Path.join(root, "note.txt"), "after withdrawal")
    assert H.SourceManager.status()[d.stream] == :closed
  end

  defp native_exchange(boot, parent) do
    fn key, request ->
      case String.split(request, " ") do
        ["J4", "H", host, seq, _, challenge, verb | _] ->
          tail = control_reply(verb, request)

          body = "J4 N #{host} #{seq} #{boot} #{challenge} #{ControlFixture.tail(verb, tail)}"
          {:ok, body <> " " <> H.Wire.mac(key, body) <> "\n"}

        ["J5", "H", host, ^boot, "7", seq, "live", pos, "0", "0", "0", _] ->
          observation_reply(parent, key, host, boot, seq, pos)
      end
    end
  end

  defp control_reply("hello", _), do: "7 arming"
  defp control_reply("disarm", _), do: "8 disarmed"

  defp control_reply("card", request),
    do: "7 card #{Enum.at(String.split(request, " "), 9)} accepted"

  defp control_reply(verb, _) when verb in ["poll", "confirm_arm"],
    do: "7 armed"

  defp observation_reply(parent, key, host, boot, seq, pos) do
    send(parent, {:focus_request, pos, self()})

    receive do
      {:observation, window, role, target} ->
        ref = "f" <> pos

        {status, role} =
          case role do
            "transition" -> {"live", "focus"}
            "focus" -> {"sample", "focus"}
            action -> {"live", action}
          end

        event = %{ref: ref, occurrence: ref, role: role, target: target, observed_us: 123}

        payload =
          JSON.encode!(%{
            boot: boot,
            epoch: 7,
            window: window,
            first_seq: String.to_integer(pos),
            events: [event]
          })

        signed =
          "J5 N #{host} #{boot} 7 #{seq} #{status} #{pos} 1 #{byte_size(payload)} 0\n" <> payload

        {:ok, signed <> H.Wire.mac(key, signed)}
    after
      1500 -> {:error, :timeout}
    end
  end

  defp local_profile(dir) do
    {model, digest} = ControlFixture.local_model()
    stream = {"desktop", "native", "live"}

    base = %{
      dir: dir,
      path: Path.join(dir, "jarvis.sqlite3"),
      helper: nil,
      model: model,
      models: [model],
      qualified_models: [model],
      git: nil
    }

    settings = %{
      "context_model_digest" => digest,
      "source_purposes" => [%{"stream" => Tuple.to_list(stream), "purposes" => ["interpret"]}]
    }

    profile = H.JournalProfile.configured(base, settings)
    {base, stream, profile}
  end

  defp listen(host) do
    gate = H.ProfileOwner.instance()
    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:jarvis, :live, :settled], &__MODULE__.settled/4, {host, gate})

    on_exit(fn -> :telemetry.detach(handler) end)
    gate
  end

  @tag :live
  @tag :slow
  @tag :tmp_dir
  @tag timeout: 120_000
  @tag reason:
         "A real local completion must settle through the live gate without supplying a conclusion."
  test "local activity interpretation settles retry, queued and ambiguous input before an owner question",
       %{tmp_dir: dir} do
    {base, stream, profile} = local_profile(dir)
    grant = Map.put(profile.live_grants[stream], :reader, self())
    boot = H.id()
    host = self()
    exchange = native_exchange(boot, host)

    run = fn key, input ->
      reply = exchange.(key, input)
      if String.contains?(input, " poll "), do: send(host, :ready)
      reply
    end

    start_supervised!(
      {H.Supervisor, Map.merge(base, %{exchange: run, live_grants: %{stream => grant}})}
    )

    assert_receive :ready, 3000
    {:ok, session, _} = H.Session.open()
    gate = listen(host)

    for {roles, expected} <- [
          {~w(invoke blocker invoke), :retry},
          {~w(invoke queue_ack), :queued},
          {~w(interaction interaction interaction), :unresolved}
        ] do
      {:ok, source} = H.LiveSource.open(gate, stream)
      window = H.id()
      target = H.id()

      Enum.reduce(roles, 1, fn role, first ->
        ref = "f#{first}"

        event = %{
          role: role,
          ref: ref,
          occurrence: ref,
          target: if(role == "interaction", do: nil, else: target),
          observed_us: first
        }

        input =
          JSON.encode!(%{boot: boot, epoch: 7, first_seq: first, window: window, events: [event]})

        assert {:ok, %{next_seq: next}} =
                 H.LiveSource.read(source, grant.capture, fn _ -> {:ok, input} end)

        next
      end)

      assert_receive :settled, 22_000

      assert {:ok, [%{model: :accepted, relation: ^expected, completion: :unknown}]} =
               H.Session.activity(session.token)
    end

    assert :ok = H.Activity.pause()
  end

  def settled(_, _, %{instance: instance}, {parent, instance}), do: send(parent, :settled)
  def settled(_, _, _, _), do: :ok
end
