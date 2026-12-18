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
