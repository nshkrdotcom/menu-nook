defmodule NookDesktop.JarvisHost.ActivityLab.Session do
  @moduledoc "Bounded volatile interpretation coordinator. Producers have one synchronous batch credit each."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  alias H.ActivityLab, as: Lab
  alias Jarvis.Core.ActivityLab, as: Core
  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  @tick 200
  @quiet 2_000_000
  @continuous 10_000_000
  @display 2_097_152
  @review_ms 1_800_000
  @terminal_history 32
  @pending_age 120_000
  @marks [:useful, :wrong, :unsupported, :disclosure, :unclear]
  @origin_counts %{
    candidate: %{measured: :candidate_measured, simulated: :candidate_simulated},
    reserved: %{measured: :reserved_measured, simulated: :reserved_simulated},
    published: %{measured: :published_measured, simulated: :published_simulated},
    queue_evicted: %{measured: :evicted_measured, simulated: :evicted_simulated}
  }
  @origin_material_counts %{
    candidate: %{measured: :candidate_measured_rows, simulated: :candidate_simulated_rows},
    reserved: %{measured: :reserved_measured_rows, simulated: :reserved_simulated_rows},
    published: %{measured: :published_measured_rows, simulated: :published_simulated_rows},
    queue_evicted: %{measured: :evicted_measured_rows, simulated: :evicted_simulated_rows}
  }

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def credit(kind), do: GenServer.call(__MODULE__, {:credit, kind})

  def ingest(run, kind, rows, health),
    do: GenServer.call(__MODULE__, {:ingest, run, kind, rows, health}, 10_000)

  def playback_ready(run), do: GenServer.call(__MODULE__, {:playback_ready, run})

  def playback_finished(run, reason),
    do: GenServer.cast(__MODULE__, {:playback_finished, self(), run, reason})

  def subscribe(token, visible), do: GenServer.call(__MODULE__, {:subscribe, token, visible})
  def visibility(token, visible), do: GenServer.call(__MODULE__, {:visibility, token, visible})
  def snapshot(token), do: GenServer.call(__MODULE__, {:snapshot, token})

  def ack(token, run, frame, revision, publication),
    do: GenServer.call(__MODULE__, {:ack, token, run, frame, revision, publication})

  def mark(token, interval, mark), do: GenServer.call(__MODULE__, {:mark, token, interval, mark})

  def playback(token, from, to, seed),
    do: GenServer.call(__MODULE__, {:playback, token, from, to, seed})

  def live(token), do: GenServer.call(__MODULE__, {:live, token})

  @impl true
  def init(_config) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :tick, 0)
    {:ok, empty(%{}, 0)}
  end

  defp empty(subscribers, revision) do
    %{
      binding: nil,
      gate: nil,
      run: nil,
      mode: :idle,
      playback_end: nil,
      playback_finished_us: nil,
      measured_recording: nil,
      seed: nil,
      started_mono: nil,
      started_utc: nil,
      from_us: nil,
      to_us: nil,
      revision: revision,
      subscribers: subscribers,
      lanes: %{measured: empty_lane(), simulated: empty_lane()},
      context: %{},
      context_bytes: 0,
      timeline: %{measured: [], simulated: []},
      omissions: [],
      pending: [],
      running: nil,
      history: [],
      reader: %{},
      scenario: %{},
      status: :waiting_authority,
      counts: %{},
      last_summary: nil,
      last_publication: nil,
      last_status: nil,
      last_busy: nil
    }
  end

  defp empty_lane do
    %{current: [], opened: nil, last_input: nil, bytes: 0, boundary: 0, coverage: 0, prior: nil}
  end

  defp put_lane(s, origin, lane), do: put_in(s, [:lanes, origin], lane)

  defp mono, do: System.monotonic_time(:microsecond)
  defp ms, do: System.monotonic_time(:millisecond)
  defp utc, do: System.system_time(:microsecond)

  defp authority do
    GenServer.call(H.Session, :activity_lab_binding, 1500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp view_authority(token, s) do
    s.binding != nil and
      GenServer.call(H.Session, {:activity_lab_view, token}, 1500) == {:ok, s.binding}
  catch
    :exit, _ -> false
  end

  defp invalidate(s) do
    if s.run do
      if s.running, do: trace(s, s.running, :settled, :stale)
      Enum.each(s.pending, &trace(s, &1, :settled, :stale))

      try do
        GenServer.call(H.Session, {:activity_lab_invalidate, s.binding, s.run}, 1500)
      catch
        :exit, _ -> :ok
      end
    end

    Enum.each(s.subscribers, fn {pid, _} -> send(pid, :lab_invalidated) end)
    Enum.each(s.subscribers, fn {_, v} -> Process.demonitor(v.monitor, [:flush]) end)
    H.DesktopTrace.lab_sample(:reader, %{status: :waiting_authority})
    H.DesktopTrace.lab_sample(:scenario, %{status: :waiting_authority})
    empty(%{}, s.revision + 1)
  end

  defp start(s, binding, gate, mode, from, to, seed) do
    %{
      s
      | binding: binding,
        gate: gate,
        run: H.id(),
        mode: mode,
        from_us: from,
        to_us: to,
        seed: seed,
        started_mono: if(mode == :live, do: mono()),
        started_utc: from || utc(),
        status: if(mode == :playback, do: :preparing_playback, else: :starting),
        revision: s.revision + 1
    }
  end

  defp refresh(s) do
    case authority() do
      {:ok, binding, gate} when binding == s.binding and gate == s.gate -> s
      {:ok, binding, gate} -> start(invalidate(s), binding, gate, :live, nil, nil, 1)
      _ -> if(s.binding, do: invalidate(s), else: s)
    end
  end

  defp producer?(:replay, pid), do: pid == Process.whereis(Lab.ReplayReader)
  defp producer?(:scenario, pid), do: pid == Process.whereis(Lab.Scenario)
  defp producer?(_, _), do: false

  @impl true
  def handle_call({:credit, kind}, {pid, _}, s) do
    reply =
      if producer?(kind, pid) and accepting?(s) and
           (kind == :replay or is_integer(s.started_mono)) do
        {:ok,
         Map.take(s, [:run, :binding, :mode, :seed, :started_mono, :started_utc, :from_us, :to_us])}
      else
        {:error, :no_credit}
      end

    {:reply, reply, s}
  end

  # A selected range does not start its clock until the reader has rebuilt
  # the committed starting context. The fictional source shares that clock.
  def handle_call({:playback_ready, run}, {pid, _}, s) do
    s = refresh(s)

    if producer?(:replay, pid) and run == s.run and s.mode == :playback do
      next =
        if is_nil(s.started_mono),
          do: %{s | started_mono: mono(), status: :playback, revision: s.revision + 1},
          else: s

      {:reply, {:ok, next.started_mono}, report(next)}
    else
      {:reply, {:error, :stale}, s}
    end
  end

  def handle_call({:ingest, run, kind, rows, health}, {pid, _}, s) do
    if producer?(kind, pid) and run == s.run and accepting?(s) and bounded_batch?(rows) do
      next =
        Enum.reduce(rows, update_producer(s, kind, health), &collect/2)
        |> prune()
        |> dispatch()
        |> report()

      {:reply, :ok, next}
    else
      {:reply, {:error, :stale}, s}
    end
  end

  def handle_call({:subscribe, token, visible}, {pid, _}, s) do
    if is_boolean(visible) and view_authority(token, s) and
         (Map.has_key?(s.subscribers, pid) or map_size(s.subscribers) < 8) do
      monitor =
        case s.subscribers[pid] do
          nil -> Process.monitor(pid)
          v -> v.monitor
        end

      v = subscriber(monitor, visible)
      {:reply, :ok, report(%{s | subscribers: Map.put(s.subscribers, pid, v)})}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:visibility, token, visible}, {pid, _}, s) do
    if is_boolean(visible) and authorized?(token, pid, s) do
      next = update_in(s.subscribers[pid], &subscriber_visibility(&1, visible))

      {:reply, :ok, report(next)}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:snapshot, token}, {pid, _}, s) do
    if authorized?(token, pid, s) do
      v = s.subscribers[pid]

      cond do
        not v.visible ->
          {:reply, {:ok, :hidden}, s}

        v.frame != nil ->
          # One outstanding frame per subscriber. Producers and model work do
          # not wait for the browser. The next credit gets a fresh snapshot.
          {:reply, {:ok, :pending}, s}

        true ->
          frame = H.id()
          publication = visible_publication(s.history)

          next =
            put_in(s.subscribers[pid], %{
              v
              | sent: s.revision,
                frame: frame,
                sent_at: ms(),
                sent_publication: publication
            })

          {:reply, {:ok, Map.put(view(next), :frame, frame)}, report(next)}
      end
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:ack, token, run, frame, revision, publication}, {pid, _}, s) do
    if authorized?(token, pid, s) and run == s.run and
         valid_ack?(s.subscribers[pid], frame, revision, publication) do
      next =
        update_in(s.subscribers[pid], fn v ->
          %{
            v
            | ack: revision,
              ack_publication: acknowledged_publication(v, revision),
              frame: nil,
              sent_at: nil,
              sent_publication: nil
          }
        end)

      {:reply, :ok, report(next)}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:mark, token, id, mark}, {pid, _}, s) do
    if authorized?(token, pid, s) and mark in @marks and
         Enum.any?(s.history, &(&1.id == id and &1.status == :published)) do
      history = Enum.map(s.history, &mark_entry(&1, id, mark))

      H.Trace.emit(:activity_lab, %{
        component: :activity_lab,
        stage: :review,
        trace: id,
        run: s.run,
        status: mark
      })

      {:reply, :ok, report(%{s | history: history, revision: s.revision + 1})}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:playback, token, from, to, seed}, {pid, _}, s) do
    if authorized?(token, pid, s) and valid_range?(from, to, seed) do
      next = restart_run(s, :playback, from, to, seed)
      {:reply, :ok, report(next)}
    else
      {:reply, {:error, :invalid_range}, s}
    end
  end

  def handle_call({:live, token}, {pid, _}, s) do
    if authorized?(token, pid, s),
      do: {:reply, :ok, report(restart_run(s, :live, nil, nil, 1))},
      else: {:reply, {:error, :denied}, s}
  end

  defp restart_run(s, mode, from, to, seed) do
    # A new review run discards old evidence and results, but keeps the
    # authorized subscriber sockets. In-flight physical work settles normally.
    if s.running, do: trace(s, s.running, :settled, :stale)
    Enum.each(s.pending, &trace(s, &1, :settled, :stale))

    try do
      GenServer.call(H.Session, {:activity_lab_invalidate, s.binding, s.run}, 1500)
    catch
      :exit, _ -> :ok
    end

    subscribers =
      Map.new(s.subscribers, fn {pid, v} -> {pid, subscriber(v.monitor, v.visible)} end)

    start(empty(subscribers, s.revision), s.binding, s.gate, mode, from, to, seed)
  end

  defp subscriber(monitor, visible) do
    %{
      monitor: monitor,
      visible: visible,
      sent: 0,
      ack: 0,
      frame: nil,
      sent_at: nil,
      sent_publication: nil,
      ack_publication: nil
    }
  end

  defp subscriber_visibility(v, visible) do
    if v.visible == visible,
      do: v,
      else: %{v | visible: visible, frame: nil, sent_at: nil, sent_publication: nil}
  end

  @doc false
  def valid_ack?(v, frame, revision, publication) do
    v.visible and is_binary(frame) and frame == v.frame and is_integer(revision) and
      revision == v.sent and publication == publication_id(v.sent_publication)
  end

  defp acknowledged_publication(%{sent_publication: nil} = v, _revision),
    do: v.ack_publication

  defp acknowledged_publication(v, revision),
    do: Map.put(v.sent_publication, :view_revision, revision)

  defp publication_id(nil), do: nil
  defp publication_id(publication), do: publication.id
  defp publication_revision(nil), do: nil
  defp publication_revision(publication), do: publication.revision

  defp visible_publication(history) do
    case Enum.find(history, &(&1.status == :published and not is_nil(&1.answer))) do
      nil -> nil
      entry -> %{id: entry.id, revision: entry.publication_revision}
    end
  end

  defp authorized?(token, pid, s),
    do: Map.has_key?(s.subscribers, pid) and view_authority(token, s)

  @impl true
  def handle_cast({:playback_finished, pid, run, reason}, %{run: run, mode: :playback} = s) do
    if producer?(:replay, pid) do
      next =
        seal_all(s, :playback_end)
        |> complete_playback(reason)
        |> dispatch()
        |> report()

      {:noreply, next}
    else
      {:noreply, s}
    end
  end

  def handle_cast(:authority_changed, s), do: {:noreply, report(refresh(s))}
  def handle_cast(_, s), do: {:noreply, s}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, @tick)
    s = refresh(s)

    s =
      Enum.reduce([:measured, :simulated], s, fn origin, acc ->
        lane = acc.lanes[origin]

        cond do
          lane.opened && mono() - lane.opened >= @continuous -> seal(acc, origin, :continuous)
          lane.last_input && mono() - lane.last_input >= @quiet -> seal(acc, origin, :quiet)
          true -> acc
        end
      end)

    {:noreply, s |> prune() |> dispatch() |> report()}
  end

  def handle_info({:activity_lab_phase, run, id, phase, at}, %{run: run, running: %{id: id}} = s) do
    running =
      case phase do
        :issued -> Map.put(s.running, :provider_issued_at, at)
        :returned -> Map.put(s.running, :provider_returned_at, at)
        _ -> s.running
      end

    {:noreply, report(%{s | running: running})}
  end

  def handle_info(
        {:activity_lab_result, run, id, result},
        %{run: run, running: %{id: id} = interval} = s
      ) do
    next = refresh(s)

    if next.run == run do
      next = finish(%{next | running: nil}, interval, result) |> dispatch() |> report()
      {:noreply, next}
    else
      {:noreply, report(next)}
    end
  end

  def handle_info({:activity_lab_result, _, _, _}, s), do: {:noreply, bump(s, :stale)}

  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    next =
      case s.subscribers[pid] do
        %{monitor: ^ref} -> %{s | subscribers: Map.delete(s.subscribers, pid)}
        _ -> s
      end

    {:noreply, report(next)}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp complete_playback(s, reason) do
    %{
      s
      | mode: :playback_done,
        playback_end: reason,
        playback_finished_us: if(reason == :playback_complete, do: s.to_us, else: display_now(s)),
        reader: Map.put(s.reader, :status, reason),
        revision: s.revision + 1
    }
  end

  # Monitor enumerations are measured context, not user activity. Keep them
  # in the private timeline; a new coordinate basis fences measured work.
  defp collect(%{origin: :measured, kind: kind} = row, s)
       when kind in [:display_begin, :display_monitor, :display_end] do
    if valid_row?(row) do
      s = recording_boundary(s, row)
      s = if kind == :display_begin do
        s |> seal(:measured, :display) |> fence(:measured, true)
      else
        s
      end
      timeline = Map.update!(s.timeline, :measured, &Core.append(&1, row))
      %{s | timeline: timeline, revision: s.revision + 1}
    else
      bump(s, :invalid_observation)
    end
  end

  defp collect(row, s) do
    if valid_row?(row) do
      s = prepare_context(s, row)
      s = append_row(s, row)

      lane = s.lanes[row.origin]

      if lane.bytes >= 131_072 or mono() - lane.opened >= @continuous,
        do: seal(s, row.origin, :budget),
        else: s
    else
      bump(s, :invalid_observation)
    end
  end

  defp valid_row?(%{
         origin: origin,
         recording: id,
         seq: seq,
         utc_us: utc,
         mono_us: mono,
         kind: kind
       }) do
    origin in [:measured, :simulated] and is_binary(id) and is_integer(seq) and seq > 0 and
      is_integer(utc) and is_integer(mono) and is_atom(kind)
  end

  defp valid_row?(_), do: false

  defp remember_context(s, %{
         origin: :measured,
         kind: :window,
         event: 0x8001,
         subject: id,
         recording: rec
       }) do
    %{s | context: Map.delete(s.context, {rec, id})}
  end

  defp remember_context(s, %{origin: :measured, kind: kind, subject: id, recording: rec} = row)
       when kind in [:window, :focus, :baseline_window] and is_integer(id) and id > 0 do
    context = Map.put(s.context, {rec, id}, row)

    context =
      if map_size(context) > 64 or :erlang.external_size(context) > 262_144,
        do: context |> Enum.sort_by(fn {_, v} -> -v.utc_us end) |> bounded(262_144) |> Map.new(),
        else: context

    %{s | context: context, context_bytes: :erlang.external_size(context)}
  end

  defp remember_context(s, _), do: s

  defp seal_all(s, reason) do
    Enum.reduce([:measured, :simulated], s, &seal(&2, &1, reason))
  end

  defp seal(s, origin, reason) do
    lane = s.lanes[origin]
    rows = Enum.reverse(lane.current)

    if rows == [] do
      s
    else
      next =
        s
        |> put_lane(origin, %{lane | current: [], opened: nil, last_input: nil, bytes: 0})
        |> Map.update!(:revision, &(&1 + 1))

      cond do
        Lab.Pending.motion_context_only?(rows) ->
          retain_motion_context(next, rows)

        Enum.any?(rows, &Core.material?/1) ->
          select_intervals(next, origin, rows, reason)

        true ->
          next = if origin == :measured, do: bump(next, :measured_context_only_rows, length(rows)), else: next
          bump(next, :idle_or_focus_only)
      end
    end
  end

  defp ranges(packet) do
    packet.order
    |> Enum.map(&packet.rows[&1])
    |> Enum.group_by(&{&1.origin, &1.recording})
    |> Enum.map(fn {{origin, id}, rows} ->
      %{
        origin: origin,
        recording: id,
        first_seq: Enum.min_by(rows, & &1.seq).seq,
        last_seq: rows |> Enum.map(&Map.get(&1, :last_seq, &1.seq)) |> Enum.max(),
        first_us: Enum.min_by(rows, & &1.utc_us).utc_us,
        last_us: rows |> Enum.map(&(Map.get(&1, :last_us) || &1.utc_us)) |> Enum.max(),
        first_page:
          rows |> Enum.map(& &1[:page]) |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end),
        last_page:
          rows |> Enum.map(& &1[:page]) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
      }
    end)
  end

  defp add_omissions(s, []), do: s

  defp add_omissions(s, rows),
    do:
      bump(
        %{s | omissions: Enum.take(Enum.reverse(rows) ++ s.omissions, 128)},
        :omitted,
        length(rows)
      )

  defp omit_interval(s, interval, reason),
    do: add_omissions(s, Lab.Pending.material_ranges(interval.packet, reason))

  defp dispatch(%{running: nil, pending: [interval | rest], binding: binding} = s)
       when not is_nil(binding) do
    if ms() - interval.sealed_at > @pending_age do
      s = omit_interval(%{s | pending: rest, last_busy: nil}, interval, :expired)
      finish(s, interval, {:error, :expired}) |> dispatch()
    else
      settle_issue(s, interval, rest, issue(s, interval))
    end
  end

  defp dispatch(s), do: s

  defp finish(s, interval, result) do
    {status, answer} =
      case result do
        {:ok, %{provenance: :experimental} = answer} -> {:published, answer}
        {:error, reason} when is_atom(reason) -> {reason, nil}
        _ -> {:invalid_schema, nil}
      end

    entry =
      interval
      |> Map.drop([:packet])
      |> Map.merge(%{
        status: status,
        publication_revision: if(answer, do: s.revision + 1),
        answer: answer,
        evidence: review_evidence(interval),
        expectation: if(interval.issued_at, do: interval.expectation),
        settled_at: ms(),
        mark: nil
      })

    trace(s, interval, if(answer, do: :published, else: :settled), status)

    summary =
      Map.take(entry, [:id, :status, :selected, :bytes, :sealed_at, :issued_at, :settled_at])

    s = settle_prior(s, interval, answer)

    publication =
      if answer,
        do: %{id: entry.id, revision: entry.publication_revision},
        else: s.last_publication

    bump(
      %{
        s
        | history: [entry | s.history],
          last_publication: publication,
          last_summary: summary,
          status: if(s.running, do: :model_running, else: status),
          revision: s.revision + 1
      },
      status
    )
    |> count_settlement(status, interval.evidence_class)
    |> count_material_settlement(status, interval)
    |> count_origin(status, interval.origin)
    |> count_origin_material(status, interval)
    |> count_publication(interval.packet, answer)
    |> prune()
  end

  # Unissued omissions need their precise ranges and disposition, not a second
  # copy of private payloads that were never sent to the model.
  defp review_evidence(%{issued_at: nil}), do: []
  defp review_evidence(interval),
    do: Enum.map(interval.packet.order, &{&1, interval.packet.rows[&1]})

  defp count_settlement(s, :queue_evicted, :motion), do: bump(s, :evicted_motion)
  defp count_settlement(s, :queue_evicted, :interaction), do: bump(s, :evicted_interaction)
  defp count_settlement(s, :queue_evicted, :transition), do: bump(s, :evicted_transition)
  defp count_settlement(s, :published, :motion), do: bump(s, :published_motion)
  defp count_settlement(s, :published, :interaction), do: bump(s, :published_interaction)
  defp count_settlement(s, :published, :transition), do: bump(s, :published_transition)
  defp count_settlement(s, _, _), do: s

  defp count_origin(s, stage, origin) do
    case get_in(@origin_counts, [stage, origin]) do
      nil -> s
      key -> bump(s, key)
    end
  end

  defp count_origin_material(s, stage, interval) do
    case get_in(@origin_material_counts, [stage, interval.origin]) do
      nil -> s
      key -> bump(s, key, Lab.Pending.material_count(interval.packet))
    end
  end

  defp count_publication(s, _packet, nil), do: s

  defp count_publication(s, packet, answer) do
    scopes = Map.values(answer.evidence_scope)
    terminal = Core.terminal_review(packet, answer)
    cited =
      answer.interpretations
      |> Enum.flat_map(fn value -> value["support"] |> Map.values() |> List.flatten() end)
      |> Enum.uniq()
      |> length()

    s
    |> bump(:published_completed_claims, Enum.count(answer.interpretations, &(&1["stage"] == "completed")))
    |> bump(:published_observed_outcomes, Enum.count(answer.interpretations, &(&1["outcome"] in ["observed_success", "observed_failure"])))
    |> bump(:published_latest_terminal_offered, terminal.offered)
    |> bump(:published_latest_terminal_matched, terminal.matched)
    |> bump(:published_scope_offered, Enum.sum(Enum.map(scopes, &length(&1.included))))
    |> bump(:published_scope_withheld, Enum.sum(Enum.map(scopes, &length(&1.excluded))))
    |> bump(:published_cited_refs, cited)
    |> bump(if(supported_claims?(answer), do: :published_with_claims, else: :published_abstention))
  end

  defp count_material_settlement(s, :published, interval) do
    s
    |> bump(:published_material_rows, Lab.Pending.material_count(interval.packet))
    |> bump(:published_completion_pairs, Core.completion_count(interval.packet))
  end

  defp count_material_settlement(s, :queue_evicted, interval) do
    s
    |> bump(:evicted_material_rows, Lab.Pending.material_count(interval.packet))
    |> bump(:evicted_completion_pairs, Core.completion_count(interval.packet))
  end

  defp count_material_settlement(s, _, %{issued_at: issued} = interval) when not is_nil(issued) do
    s
    |> bump(:unpublished_reserved_material_rows, Lab.Pending.material_count(interval.packet))
    |> bump(:unpublished_reserved_completion_pairs, Core.completion_count(interval.packet))
  end

  defp count_material_settlement(s, _, interval) do
    s
    |> bump(:unissued_material_rows, Lab.Pending.material_count(interval.packet))
    |> bump(:unissued_completion_pairs, Core.completion_count(interval.packet))
  end

  defp supported_claims?(answer) do
    Enum.any?(answer.interpretations, fn value ->
      Enum.any?(~w(activity stage outcome objective change next_question), fn field ->
        value[field] not in ["unknown", ""] and value["support"][field] != []
      end)
    end)
  end

  defp categorical_claims?(answer) do
    Enum.any?(answer.interpretations, fn value ->
      Enum.any?(~w(activity stage outcome), &(value[&1] != "unknown"))
    end)
  end

  defp settle_prior(s, _interval, nil), do: s

  defp settle_prior(s, interval, answer) do
    scope = prior_scope(Map.values(interval.packet.rows))

    cond do
      not Lab.Pending.same_coverage?(interval, s.lanes[interval.origin].coverage) ->
        bump(s, :prior_boundary_rejected)

      not categorical_claims?(answer) or is_nil(scope) ->
        s

      true ->
        prior = %{
          at: ms(),
          scope: scope.identity,
          last_seq: scope.last_seq,
          summary: %{
            interval: interval.id,
            claims:
              Enum.map(answer.interpretations, &Map.take(&1, ~w(subject activity stage outcome)))
          }
        }

        put_in(s, [:lanes, interval.origin, :prior], prior)
    end
  end

  defp prune(s) do
    now = ms()
    # Terminal pressure must not crowd validated results out of the review
    # budget. Keep newest results first, then recent terminal dispositions;
    # both classes still obey the same age and total byte limits.
    {published, terminal} =
      s.history
      |> Enum.filter(&(now - &1.settled_at < @review_ms))
      |> Enum.split_with(&(&1.status == :published))

    history = Enum.take(published, 100) ++ Enum.take(terminal, @terminal_history)

    history =
      Enum.map(history, fn entry ->
        if now - entry.settled_at >= div(Core.context_us(), 1000),
          do: %{entry | evidence: [], answer: nil, expectation: nil},
          else: entry
      end)

    cutoff = display_now(s) - Core.context_us()
    timeline = prune_timeline(s.timeline, cutoff)
    context = s.context |> Enum.filter(fn {_, r} -> r.utc_us >= cutoff end) |> Map.new()

    reserved =
      :erlang.external_size({s.lanes, context, timeline, s.pending, s.running, s.omissions})

    {kept, _} =
      Enum.reduce(history, {[], reserved}, fn entry, {acc, used} ->
        size = :erlang.external_size(entry)

        if used + size > @display,
          do: {acc, used},
          else: {[entry | acc], used + size}
      end)

    lanes = Map.new(s.lanes, fn {origin, lane} ->
      prior = if lane.prior && now - lane.prior.at < @pending_age, do: lane.prior, else: nil
      {origin, %{lane | prior: prior}}
    end)

    %{
      s
      | history: kept |> Enum.reverse() |> Enum.sort_by(& &1.settled_at, :desc),
        timeline: timeline,
        context: context,
        lanes: lanes,
        context_bytes: :erlang.external_size(context)
    }
  end

  # The display is not a model packet. Keep each source's chronological
  # evidence independently of model dispatch, quiet timers and other producers.
  # At most 128 rows and 192 KiB per source, within the former recent budget.
  defp prune_timeline(timeline, cutoff) do
    Map.new(timeline, fn {origin, rows} ->
      kept = rows |> Enum.filter(&(&1.utc_us >= cutoff)) |> Enum.take(128) |> bounded(196_608)
      {origin, kept}
    end)
  end

  defp timeline_rows(timeline) do
    timeline |> Map.values() |> List.flatten() |> Core.order() |> Enum.take(-128)
  end

  defp bounded(rows, bytes) do
    {kept, _} =
      Enum.reduce_while(rows, {[], 0}, fn row, {acc, used} ->
        size = :erlang.external_size(row)

        if used + size <= bytes,
          do: {:cont, {[row | acc], used + size}},
          else: {:halt, {acc, used}}
      end)

    Enum.reverse(kept)
  end

  defp display_now(%{mode: :playback_done, playback_finished_us: us}), do: us

  defp display_now(%{mode: :playback, started_mono: m, from_us: from, to_us: to}) do
    if is_integer(m), do: min(to, from + max(0, mono() - m)), else: from
  end

  defp display_now(_), do: utc()

  defp bump(s, key, n \\ 1), do: %{s | counts: Map.update(s.counts, key, n, &(&1 + n))}

  defp trace(s, interval, stage, status) do
    # Separate measured and synthetic ranges, never source identifiers which
    # contain app/document content. One selected + one terminal event per range.
    Enum.each(interval.ranges, fn range ->
      H.Trace.emit(:activity_lab, %{
        component: :activity_lab,
        stage: stage,
        status: status,
        trace: interval.id,
        packet: interval.id,
        attempt: 1,
        view_revision: if(stage == :published, do: s.revision + 1),
        run: s.run,
        epoch: if(s.binding, do: elem(s.binding, 1)),
        recording: range.recording,
        kind: range.origin,
        first_page: range.first_page,
        last_page: range.last_page,
        first_seq: range.first_seq,
        end_seq: range.last_seq,
        first_us: range.first_us,
        last_us: range.last_us,
        count: interval.selected,
        bytes: interval.bytes,
        reason: interval.reason,
        seed: s.seed,
        scenario_version: Lab.Scenario.version(),
        queue_ms:
          if(interval.issued_at,
            do: interval.issued_at - interval.sealed_at,
            else: ms() - interval.sealed_at
          ),
        duration_ms: if(interval.issued_at, do: ms() - interval.issued_at)
      })
    end)
  end

  defp report(s) do
    subscribers = Map.values(s.subscribers)
    visible = Enum.filter(subscribers, & &1.visible)
    waiting = Enum.filter(visible, & &1.frame)
    rendered = subscribers |> Enum.map(& &1.ack_publication) |> Enum.reject(&is_nil/1)
    publication = Enum.max_by(rendered, & &1.revision, fn -> nil end)
    oldest = waiting |> Enum.map(&(ms() - &1.sent_at)) |> Enum.max(fn -> 0 end)

    H.DesktopTrace.lab_sample(:session, %{
      status: s.status,
      playback_end: s.playback_end,
      run: s.run,
      mode: s.mode,
      revision: s.revision,
      subscribers: length(subscribers),
      visible_subscribers: length(visible),
      awaiting_subscribers: length(waiting),
      oldest_render_wait_ms: oldest,
      published_id: publication_id(s.last_publication),
      published_revision: publication_revision(s.last_publication),
      rendered_publication_id: publication_id(publication),
      rendered_publication_revision: publication_revision(publication),
      rendered_publication_view_revision: if(publication, do: publication.view_revision),
      sent_revision: subscribers |> Enum.map(& &1.sent) |> Enum.max(fn -> 0 end),
      rendered_revision: subscribers |> Enum.map(& &1.ack) |> Enum.max(fn -> 0 end),
      pending: length(s.pending),
      running: if(s.running, do: s.running.id),
      oldest_wait_ms: oldest_wait(s.pending),
      context_bytes: s.lanes.measured.bytes + s.lanes.simulated.bytes + s.context_bytes,
      counts: s.counts,
      last_summary: s.last_summary,
      sampled_at_ms: System.system_time(:millisecond)
    })

    s
  end

  defp view(s) do
    health = H.DesktopTrace.snapshot()
    reader = get_in(health, [:lab, :reader]) || %{}
    scenario = get_in(health, [:lab, :scenario]) || %{}

    %{
      playback_end: s.playback_end,
      from_us: s.from_us,
      to_us: s.to_us,
      run: s.run,
      mode: s.mode,
      revision: s.revision,
      seed: s.seed,
      status: s.status,
      reader: producer_view(s.reader, reader, s.run, s.playback_end),
      scenario: producer_view(s.scenario, scenario, s.run, nil),
      counts: s.counts,
      omissions: s.omissions,
      timeline: timeline_rows(s.timeline),
      history: s.history,
      pending: Enum.map(s.pending, &Map.drop(&1, [:packet, :expectation])),
      running: if(s.running, do: Map.drop(s.running, [:packet, :expectation])),
      health: health
    }
  end

  # Polling/idle reader transitions do not require a synthetic ingest just
  # to make health current. Never display another run's producer state.
  defp producer_view(saved, %{run: run} = latest, run, terminal) do
    merged = Map.merge(saved, latest)
    if terminal, do: Map.put(merged, :status, terminal), else: merged
  end

  defp producer_view(saved, _, _, terminal) do
    if terminal, do: Map.put(saved, :status, terminal), else: saved
  end

  defp accepting?(s), do: not is_nil(s.binding) and s.mode in [:live, :playback]

  defp bounded_batch?(rows),
    do: is_list(rows) and length(rows) <= 4096 and :erlang.external_size(rows) <= @display

  defp update_producer(s, :replay, health), do: %{s | reader: health}

  defp update_producer(s, :scenario, health), do: %{s | scenario: health}

  defp mark_entry(%{id: id} = row, id, mark), do: Map.put(row, :mark, mark)
  defp mark_entry(row, _, _), do: row

  defp valid_range?(from, to, seed)
       when is_integer(from) and is_integer(to) and is_integer(seed) do
    seed in 0..2_147_483_647 and from < to and to <= utc() and to - from <= 3_600_000_000 and
      from >= utc() - 604_800_000_000
  end

  defp valid_range?(_, _, _), do: false

  defp prepare_context(s, row) do
    s = recording_boundary(s, row)
    s = if Core.boundary?(row), do: advance_boundary(s, row), else: s
    remember_context(s, row)
  end

  defp recording_boundary(s, %{origin: :measured, recording: recording}) do
    if s.measured_recording && s.measured_recording != recording do
      s = seal_all(s, :recording_boundary)
      s = Enum.reduce([:measured, :simulated], s, &fence(&2, &1, true))
      %{s | measured_recording: recording, context: %{}, context_bytes: 0}
    else
      %{s | measured_recording: recording}
    end
  end

  defp recording_boundary(s, _), do: s

  defp fence(s, origin, coverage?) do
    lane = s.lanes[origin]
    lane = %{lane | boundary: lane.boundary + 1}
    lane = if coverage?, do: %{lane | coverage: lane.coverage + 1, prior: nil}, else: lane
    put_lane(s, origin, lane)
  end

  defp advance_boundary(s, row) do
    origins = Lab.Pending.boundary_origins(row)
    s =
      if origins == [:measured] and Enum.any?(s.lanes.simulated.current, &Core.material?/1),
        do: bump(s, :measured_boundary_deferrals),
        else: s

    coverage? = Lab.Pending.coverage_boundary?(row)

    s = Enum.reduce(origins, s, fn origin, acc ->
      acc |> seal(origin, Lab.Pending.boundary_reason(row)) |> fence(origin, coverage?)
    end)

    if coverage? and row.origin == :measured,
      do: %{s | context: %{}, context_bytes: 0},
      else: s
  end

  defp append_row(s, row) do
    lane = s.lanes[row.origin]
    old = List.first(lane.current)
    current = Core.append(lane.current, row)
    timeline = Map.update!(s.timeline, row.origin, &Core.append(&1, row))
    head = hd(current)
    merged = merged_movement?(old, head)
    delta = :erlang.external_size(head) - if(merged, do: :erlang.external_size(old), else: 0)

    lane = %{lane |
      current: current,
      bytes: max(0, lane.bytes + delta),
      opened: lane.opened || mono(),
      last_input: if(Core.material?(row), do: mono(), else: lane.last_input)
    }

    s = put_lane(s, row.origin, lane)
    s = %{s | timeline: timeline, revision: s.revision + 1}

    count = Map.get(row, :count, 1)
    s = bump(s, if(row.origin == :measured, do: :measured_read, else: :simulated_read), count || 0)

    s =
      if row.origin == :measured and row.kind == :gap and row[:reason] == "excluded_context" do
        s |> bump(:known_exclusion_markers) |> bump(:known_exclusion_reports, count || 0)
      else
        s
      end

    if merged, do: bump(s, :movement_reduced), else: s
  end

  defp merged_movement?(%{kind: :movement, seq: seq, recording: recording}, %{
         kind: :movement,
         seq: seq,
         recording: recording
       }),
       do: true

  defp merged_movement?(_, _), do: false

  # Earlier known window observations can support only their own incarnation.
  defp earlier_context(context, rows) do
    first_by_recording =
      rows
      |> Enum.group_by(& &1.recording)
      |> Map.new(fn {id, group} -> {id, Enum.min_by(group, & &1.seq).seq} end)

    ids =
      rows
      |> Enum.flat_map(fn r ->
        for id <- [r[:foreground], r[:pointer], r[:subject]],
            is_integer(id) and id > 0,
            do: {r.recording, id}
      end)
      |> Enum.uniq()

    context
    |> Map.take(ids)
    |> Map.values()
    |> Enum.filter(fn r ->
      first = first_by_recording[r.recording]

      is_integer(first) and r.seq < first and
        r.utc_us >= List.first(rows).utc_us - Core.context_us()
    end)
  end

  # A prior is a non-citable hypothesis for the same observed subject, not a
  # lane-wide summary that can leak across fictional stories or window IDs.
  defp prior_scope(rows) do
    material = Enum.filter(rows, &Core.material?/1)

    identities =
      material
      |> Enum.map(&{&1.origin, &1.recording, &1[:subject], &1[:story]})
      |> Enum.uniq()

    case identities do
      [{_, _, subject, _} = identity] when not is_nil(subject) ->
        %{identity: identity, first_seq: Enum.min_by(material, & &1.seq).seq,
          last_seq: Enum.max(Enum.map(material, &Map.get(&1, :last_seq, &1.seq)))}

      _ -> nil
    end
  end

  defp prior_for_rows(nil, _rows), do: nil

  defp prior_for_rows(prior, rows) do
    scope = prior_scope(rows)

    if scope && scope.identity == prior.scope && scope.first_seq > prior.last_seq &&
         ms() - prior.at < @pending_age,
      do: prior.summary,
      else: nil
  end

  defp select_intervals(s, origin, rows, reason) do
    lane = s.lanes[origin]
    earlier = if origin == :measured, do: earlier_context(s.context, rows), else: []
    prior = prior_for_rows(lane.prior, rows)
    {packets, omitted} = Core.packets(earlier ++ rows, prior)

    next =
      Enum.reduce(packets, add_omissions(s, omitted), fn packet, acc ->
        enqueue_interval(acc, origin, packet, reason, omitted == [])
      end)

    if omitted == [], do: next, else: fence(next, origin, true)
  end

  defp retain_motion_context(s, rows) do
    material = Enum.filter(rows, &Core.material?/1)

    # A deliberate context-only disposition is not model coverage and not a
    # pressure eviction. Count both reduced rows and original mouse reports.
    # The same precise ranges are visible in the private omission list.
    s
    |> bump(:motion_context_intervals)
    |> bump(:motion_context_rows, length(material))
    |> bump(:motion_context_reports, Enum.sum(Enum.map(material, &Map.get(&1, :count, 1))))
    |> add_omissions(Lab.Pending.material_row_ranges(material, :motion_context_only))
    |> fence(:measured, true)
  end

  defp enqueue_interval(s, origin, packet, reason, mergeable) do
    rows = Map.values(packet.rows)

    cond do
      Lab.Pending.motion_context_only?(rows) ->
        retain_motion_context(s, rows)

      Enum.any?(rows, &Core.material?/1) ->
        interval = %{
          id: H.id(),
          packet: packet,
          evidence_class: Lab.Pending.evidence_class(packet),
          reason: reason,
          origin: origin,
          boundary: s.lanes[origin].boundary,
          coverage: s.lanes[origin].coverage,
          mergeable: mergeable,
          sealed_at: ms(),
          issued_at: nil,
          provider_issued_at: nil,
          provider_returned_at: nil,
          expectation: packet_expectations(packet),
          ranges: ranges(packet),
          bytes: byte_size(packet.json),
          selected: length(packet.order)
        }

        s =
          s
          |> count_candidate(interval.evidence_class)
          |> count_origin(:candidate, origin)
          |> count_origin_material(:candidate, interval)
          |> bump(:candidate_material_rows, Lab.Pending.material_count(packet))
          |> bump(:candidate_completion_pairs, Core.completion_count(packet))

        admit_pending(s, interval)

      true ->
        bump(s, :context_only)
    end
  end

  # Truth must follow the frozen scenario story, not the most recently
  # emitted batch (which may already be from the next story). No truth is
  # added to packet rows, model projection or operational trace.
  defp packet_expectations(packet) do
    packet.rows
    |> Map.values()
    |> Enum.filter(&(&1.origin == :simulated and is_integer(&1[:story])))
    |> Enum.map(& &1.story)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{&1, Lab.Scenario.expectation(&1)})
  end

  defp count_candidate(s, :transition), do: bump(s, :candidate_transition)
  defp count_candidate(s, :interaction), do: bump(s, :candidate_interaction)
  defp count_candidate(s, :motion), do: bump(s, :candidate_motion)

  defp admit_pending(s, interval) do
    # Only the latest pending packet of this source is adjacent in its own
    # receipt order. Intervening packets of the other origin are independent.
    # Keep its original FIFO slot and deadline; eviction fences both survivors.
    case Enum.find_index(Enum.reverse(s.pending), &(&1.origin == interval.origin)) do
      nil -> queue_pending(s, interval)
      offset ->
        index = length(s.pending) - 1 - offset
        last = Enum.at(s.pending, index)

        if last.id == s.last_busy do
          queue_pending(s, interval)
        else
          case Lab.Pending.merge(last, interval) do
            {:ok, packet} -> coalesce_pending(s, index, last, interval, packet)
            :separate -> queue_pending(s, interval)
          end
        end
    end
  end

  defp queue_pending(s, interval) do
    # A producer credit can contain several complete intervals. Do not evict
    # one merely because dispatch normally occurs after the entire batch.
    # Try the free running slot before shedding; a known busy slot is retried
    # through the existing tick/result path, not once per new observation.
    s =
      if is_nil(s.running) and is_nil(s.last_busy) and length(s.pending) == 2,
        do: dispatch(s),
        else: s

    trace(s, interval, :selected, :queued)
    limit_pending(bump(s, :sealed), s.pending ++ [interval])
  end

  defp coalesce_pending(s, index, last, incoming, packet) do
    merged = %{
      last
      | packet: packet,
        evidence_class: Lab.Pending.evidence_class(packet),
        expectation: packet_expectations(packet),
        ranges: ranges(packet),
        bytes: byte_size(packet.json),
        selected: length(packet.order)
    }

    trace(s, merged, :selected, :coalesced)
    # Count newly recovered terminal pairs separately: neither input candidate
    # may have contained a full pair before this same-boundary merge.
    recovered = max(0, Core.completion_count(packet) - Core.completion_count(last.packet) - Core.completion_count(incoming.packet))

    %{s | pending: List.replace_at(s.pending, index, merged)}
    |> bump(:coalesced)
    |> bump(:coalesced_completion_pairs, recovered)
  end

  defp limit_pending(s, pending) when length(pending) > 2 do
    {dropped, kept} = Lab.Pending.evict(pending)
    busy = if s.last_busy == dropped.id, do: nil, else: s.last_busy
    s = omit_interval(%{s | pending: kept, last_busy: busy}, dropped, :queue_evicted)
    finish(s, dropped, {:error, :queue_evicted})
  end

  defp limit_pending(s, pending), do: %{s | pending: pending}

  defp issue(s, interval) do
    GenServer.call(
      H.Session,
      {:activity_lab_issue, s.binding, s.run, interval.id, interval.packet},
      3000
    )
  catch
    :exit, _ -> {:error, :issue_unknown}
  end

  defp settle_issue(s, interval, rest, :ok) do
    issued = %{interval | issued_at: ms()}
    trace(s, issued, :reserved, :ok)
    scope = Core.scope_counts(interval.packet)

    %{s | running: issued, pending: rest, status: :model_running, last_busy: nil}
    |> bump(:reserved)
    |> count_origin(:reserved, interval.origin)
    |> count_origin_material(:reserved, interval)
    |> bump(:reserved_material_rows, Lab.Pending.material_count(interval.packet))
    |> bump(:reserved_completion_pairs, Core.completion_count(interval.packet))
    |> bump(:reserved_scope_offered, scope.included)
    |> bump(:reserved_scope_withheld, scope.withheld)
  end

  defp settle_issue(s, interval, _rest, {:error, :model_busy}) do
    if s.last_busy != interval.id, do: trace(s, interval, :reserved, :model_busy)
    %{s | status: :model_busy, last_busy: interval.id}
  end

  defp settle_issue(s, interval, rest, {:error, reason}) do
    s = omit_interval(%{s | pending: rest, status: reason, last_busy: nil}, interval, reason)
    finish(s, interval, {:error, reason}) |> dispatch()
  end

  defp settle_issue(s, interval, rest, _) do
    s = omit_interval(%{s | pending: rest, last_busy: nil}, interval, :issue_unknown)
    finish(s, interval, {:error, :issue_unknown}) |> dispatch()
  end

  defp oldest_wait([first | _]), do: ms() - first.sealed_at
  defp oldest_wait(_), do: 0
end
