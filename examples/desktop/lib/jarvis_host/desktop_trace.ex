defmodule NookDesktop.JarvisHost.DesktopTrace do
  @moduledoc "Content-free operational gauges, source transitions and bounded multi-day rollups."
  use GenServer, restart: :temporary

  @roles ~w(focus gap invoke blocker queue_ack)a
  @errors ~w(busy capacity unavailable timeout ack_pending invalid_page other invalid_frame invalid_mac binding_mismatch rejected_frame transport_failed decode_failed admission_failed)a
  @counters @roles ++ @errors ++ ~w(coalesced pages items disconnects)a
  @stream {"desktop", "native", "measured"}
  @period 30_000
  @budget 6 * 1024
  @rotate_age 302_400_000
  @expiry 604_800_000
  @native_keys ~w(focus_changes hook_errors uia_errors subscribed subscription_errors status_errors invocations statuses unrecognized_status wrong_process unsupported_control protected_control invalid_identity stale actions retained overflow saved save_errors live_depth retained_depth)
  @recorder_keys ~w(mouse_received window_received excluded committed known_lost queued_bytes oldest_ms heartbeat_ms state)a
  @lab_keys %{
    reader:
      ~w(status run cursor high lower recording last_seq read pages gaps reconstructed baseline display_status display_monitor_count display_complete_count display_partial_count window_state_count baseline_page sqlite_version native_version drift_us sampled_at_ms earliest_us latest_us writer_page writer_seq writer_sample_us commit_us db_bytes free_bytes freelist_bytes commit_lt10 commit_lt50 commit_lt100 commit_ge100 sqlite_code wal_frames checkpointed writer_committed writer_excluded writer_lost refused_page recording_epoch boot frequency end_reason credit_wait_ms)a,
    scenario:
      ~w(status run recording scenario_version seed story synthetic_last emitted missed drift_us next_due_us sampled_at_ms)a,
    session:
      ~w(status playback_end run mode revision subscribers visible_subscribers awaiting_subscribers oldest_render_wait_ms published_id published_revision rendered_publication_id rendered_publication_revision rendered_publication_view_revision sent_revision rendered_revision pending running oldest_wait_ms context_bytes counts last_summary sampled_at_ms)a
  }
  @count_keys ~w(measured_read simulated_read movement_reduced invalid_observation sealed coalesced prior_boundary_rejected omitted queue_evicted evicted_motion evicted_interaction evicted_transition published_motion published_interaction published_transition published_with_claims published_abstention measured_boundary_deferrals candidate_measured candidate_simulated reserved_measured reserved_simulated published_measured published_simulated evicted_measured evicted_simulated measured_context_only_rows candidate_transition candidate_interaction candidate_motion candidate_completion_pairs coalesced_completion_pairs reserved_completion_pairs published_completion_pairs evicted_completion_pairs unpublished_reserved_completion_pairs unissued_completion_pairs published_completed_claims published_observed_outcomes published_latest_terminal_offered published_latest_terminal_matched known_exclusion_markers known_exclusion_reports motion_context_intervals motion_context_rows motion_context_reports candidate_measured_rows candidate_simulated_rows reserved_measured_rows reserved_simulated_rows published_measured_rows published_simulated_rows evicted_measured_rows evicted_simulated_rows candidate_material_rows reserved_material_rows evicted_material_rows published_material_rows unpublished_reserved_material_rows unissued_material_rows reserved_scope_offered reserved_scope_withheld published_scope_offered published_scope_withheld published_cited_refs expired context_only idle_or_focus_only reserved published stale unsupported_or_schema disclosure invalid_schema model_unavailable model_quarantined model_changed context_unavailable context_exceeded decode_failed provider_unavailable timeout denied settlement_unavailable issue_unknown interrupted invalid_completion useful wrong unsupported unclear)a
  @summary_keys ~w(id status selected bytes sealed_at issued_at settled_at)a
  @id_keys ~w(run recording running id boot published_id rendered_publication_id)a

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(__MODULE__, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    config = Keyword.get(opts, :config, %{})

    dir =
      Keyword.get(opts, :dir, Map.get(config, :trace_dir, System.get_env("MENU_NOOK_TRACE_DIR")))

    flags = %{
      retain: get_in(config, [:sources, @stream, :retain_activity]) == true,
      interpret: not is_nil(get_in(config, [:live_grants, @stream, :interpret])),
      memory: not is_nil(config[:memory])
    }

    :ets.insert(__MODULE__, [
      {:configured, flags},
      {:state, :waiting},
      {:history, if(dir, do: :pending, else: :disabled)}
    ])

    path = dir && Path.join(dir, "desktop-trace.jsonl")
    {first, last} = bounds(path)
    {old_first, old_last} = bounds(path && path <> ".1")
    last = last || old_last
    if path, do: Process.send_after(self(), :flush, 3000)
    :ets.insert(__MODULE__, {:history_range, history_range(old_first || first, last)})

    {:ok,
     %{
       path: path,
       max: Keyword.get(opts, :max_bytes, 64 * 1024 * 1024),
       clock: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end),
       first: first,
       old_first: old_first,
       last: last,
       seq: field(last, "last_seq") || 0,
       boot: field(last, "boot_id"),
       period: sample_period(last),
       failed: 0
     }}
  end

  def observe(%{reported_state: state, metrics: metrics, epoch: epoch, boot: boot} = frame) do
    tray = :crypto.hash(:sha256, boot) |> binary_part(0, 8) |> Base.encode16(case: :lower)
    now = System.system_time(:millisecond)
    recorder = frame |> Map.get(:recorder, %{}) |> Map.take(@recorder_keys) |> safe_map()
    previous = lookup(:replay_sample)

    rates =
      case previous do
        %{tray: ^tray, epoch: ^epoch, at: at, totals: old} when now > at ->
          Map.new(
            [:mouse_received, :window_received, :committed, :excluded, :known_lost],
            fn key ->
              a = recorder[key]
              b = old[key]

              {key,
               if(is_integer(a) and is_integer(b) and a >= b,
                 do: div((a - b) * 1000, now - at),
                 else: nil
               )}
            end
          )

        _ ->
          %{}
      end

    :ets.insert(__MODULE__, [
      {:state, safe(state)},
      {:native, metrics |> Map.take(@native_keys) |> safe_map()},
      {:epoch, epoch},
      {:tray, tray},
      {:seen_at_ms, now},
      {:replay, recorder},
      {:rates_per_second, rates},
      {:replay_sample, %{tray: tray, epoch: epoch, at: now, totals: recorder}}
    ])
  rescue
    ArgumentError -> :ok
  end

  def disconnected do
    :ets.insert(__MODULE__, {:state, :disconnected})
    count(:disconnects)
  rescue
    ArgumentError -> :ok
  end

  # Strict stage-specific keys and scalar types; scenario expectation, title,
  # packet, response and arbitrary error messages can never reach this table.
  def lab_sample(stage, sample) when is_map_key(@lab_keys, stage) and is_map(sample) do
    data =
      sample
      |> Map.take(@lab_keys[stage])
      |> Enum.map(fn
        {:counts, counts} when is_map(counts) ->
          {:counts, counts |> Map.take(@count_keys) |> safe_map()}

        {:last_summary, summary} when is_map(summary) ->
          {:last_summary, summary |> Map.take(@summary_keys) |> safe_map()}

        {key, value} when key in [:sqlite_version, :native_version] ->
          {key,
           if(
             is_binary(value) and byte_size(value) <= 24 and
               Regex.match?(~r/\A[0-9]+\.[0-9]+\.[0-9]+\z/, value),
             do: value
           )}

        {key, value} ->
          {key, safe_key(key, value)}
      end)
      |> Map.new()

    :ets.insert(__MODULE__, {{:lab, stage}, data})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def lab_sample(_, _), do: :ok

  defp safe_map(map), do: Map.new(map, fn {key, value} -> {key, safe_key(key, value)} end)

  defp safe_key(key, value)
       when key in @id_keys and is_binary(value) and byte_size(value) == 32 do
    if Regex.match?(~r/\A[0-9a-f]{32}\z/, value), do: value
  end

  defp safe_key(_, value), do: safe(value)
  defp safe(value) when is_integer(value) or is_boolean(value) or is_atom(value), do: value
  defp safe(_), do: nil

  def source({"desktop", "native", stream}, {:live, %{events: [%{role: role}]}})
      when role in @roles do
    count(role)
    recovered(stream, :live)
  end

  def source({"desktop", "native", "live"}, :empty) do
    count(:coalesced)
    recovered("live", :idle)
  end

  def source(@stream, {:page, size}) do
    count(:pages)
    count(:items, size)
    recovered("measured", :committed)
  end

  def source({"desktop", "native", stream}, {:error, reason}) do
    code = if reason in @errors, do: reason, else: :other
    count(code)
    kind = stream_kind(stream)
    now = System.system_time(:millisecond)
    old = lookup({:stream, kind}) || %{}
    same = old[:status] == code

    :ets.insert(
      __MODULE__,
      {{:stream, kind},
       %{
         status: code,
         first_ms: if(same, do: old.first_ms, else: now),
         last_ms: now,
         count: if(same, do: old.count + 1, else: 1),
         last_good_ms: old[:last_good_ms]
       }}
    )

    unless same,
      do:
        Jarvis.Diagnostics.emit(:source_failure, %{
          component: :native,
          kind: kind,
          status: :error,
          reason: code
        })
  rescue
    ArgumentError -> :ok
  end

  def source({"desktop", "native", stream}, :empty), do: recovered(stream, :idle)

  def source({"desktop", "native", stream}, {:ok, status}),
    do: recovered(stream, if(is_atom(status), do: status, else: :ok))

  def source(_, _), do: :ok

  defp recovered(stream, status) do
    kind = stream_kind(stream)
    old = lookup({:stream, kind}) || %{}
    now = System.system_time(:millisecond)

    if old[:status] in @errors do
      Jarvis.Diagnostics.emit(:source_failure, %{
        component: :native,
        kind: kind,
        status: :recovered,
        reason: old.status,
        duration_ms: now - old.first_ms,
        count: old.count
      })
    end

    :ets.insert(__MODULE__, {{:stream, kind}, %{status: status, last_good_ms: now, last_ms: now}})
  rescue
    ArgumentError -> :ok
  end

  defp stream_kind("live"), do: :live
  defp stream_kind(_), do: :retained

  defp lookup(key) do
    case :ets.lookup(__MODULE__, key) do
      [{^key, value}] -> value
      _ -> nil
    end
  end

  defp count(key, amount \\ 1) when key in @counters do
    :ets.update_counter(__MODULE__, key, amount, {key, 0})
  rescue
    ArgumentError -> :ok
  end

  def snapshot do
    rows = Map.new(:ets.tab2list(__MODULE__))
    counts = Map.new(@counters, &{&1, Map.get(rows, &1, 0)})
    now = System.system_time(:millisecond)
    stages = current_lab_stages(rows)
    sources = Map.new([:live, :retained], fn key -> {key, rows[{:stream, key}] || %{}} end)

    base =
      Map.take(rows, [
        :configured,
        :state,
        :native,
        :epoch,
        :tray,
        :seen_at_ms,
        :replay,
        :rates_per_second,
        :history,
        :history_range,
        :history_last_write_ms,
        :history_failed_periods
      ])

    base
    |> Map.merge(%{
      host: counts,
      lab: stages,
      sources: sources,
      sample_age_ms: if(is_integer(rows[:seen_at_ms]), do: max(0, now - rows.seen_at_ms)),
      first_blocked: first_blocked(base, stages, now)
    })
  rescue
    ArgumentError -> %{state: :unavailable, first_blocked: :trace_unavailable}
  end

  # Producers and the coordinator publish independently. Never attribute a
  # previous run's completion, loss or failure counters to a new selection.
  defp current_lab_stages(rows) do
    session = rows[{:lab, :session}] || %{}
    run = session[:run]

    Map.new([:reader, :scenario], fn stage ->
      sample = rows[{:lab, stage}] || %{}

      current =
        cond do
          sample[:run] == run -> sample
          run -> %{status: :starting, run: run}
          true -> %{status: :waiting_authority}
        end

      {stage, current}
    end)
    |> Map.put(:session, session)
  end

  defp first_blocked(base, stages, now) do
    authority_fault(base, now) || recorder_fault(base[:replay] || %{}) ||
      reader_fault(stages.reader) ||
      scenario_fault(stages.scenario) || inference_fault(stages.session) ||
      presentation_fault(stages.session) || acquisition_fault(base) ||
      %{stage: :none, reason: :no_supported_fault}
  end

  @impl true
  def handle_info(:flush, s) do
    if s.path, do: Process.send_after(self(), :flush, @period)

    case persist(s) do
      {:ok, next} ->
        :ets.insert(__MODULE__, [
          {:history, :ok},
          {:history_last_write_ms, field(next.last, "captured_at_ms")},
          {:history_range, history_range(next.old_first || next.first, next.last)},
          {:history_failed_periods, next.failed}
        ])

        {:noreply, next}

      {:skip, next} ->
        {:noreply, next}

      _ ->
        :ets.insert(__MODULE__, {:history, :write_failed})
        {:noreply, %{s | failed: s.failed + 1}}
    end
  end

  defp persist(%{path: nil} = s), do: {:skip, s}

  defp persist(s) do
    now = s.clock.()
    period = div(now, @period)
    # A restart cannot reopen the byte budget of the current period.
    if s.period && period <= s.period do
      if period < s.period, do: :ets.insert(__MODULE__, {:history, :clock_regression})
      {:skip, s}
    else
      append_rollup(s, now, period, Jarvis.Diagnostics.snapshot(1024))
    end
  rescue
    _ -> :error
  end

  defp compact_snapshot(snapshot) do
    # The live view has full gauges. The periodic budget prioritizes current
    # source/consumer positions, rate, fault and last attempt over old detail.
    snapshot
    |> Map.drop([:history_range])
    |> Map.update(:lab, %{}, fn stages ->
      Map.new(stages, fn {key, group} -> {key, Map.reject(group, fn {_, v} -> is_nil(v) end)} end)
    end)
  end

  defp fit(base, fresh, count) do
    base =
      if byte_size(JSON.encode!(base)) + 1 > @budget - 512 do
        update_in(base["desktop"], &Map.drop(&1, [:native, :host, :sources]))
        |> Map.put("rollup_compacted", true)
      else
        base
      end

    # Coalesce repeated error signatures; keep newest occurrence with count
    # and earliest timestamp. Keep distinct interval terminals before samples.
    rows =
      fresh
      |> Enum.group_by(fn row ->
        if row["event"] == "activity_lab" and row["trace"],
          do: {row["trace"], row["stage"], row["kind"], row["status"]},
          else: {row["event"], row["component"], row["stage"], row["reason"], row["status"]}
      end)
      |> Enum.map(fn {_, group} ->
        last = List.last(group)

        if length(group) == 1,
          do: last,
          else:
            Map.merge(last, %{
              "occurrences" => length(group),
              "first_utc_ms" => hd(group)["utc_ms"]
            })
      end)
      |> Enum.sort_by(fn row ->
        {if(row["stage"] in ~w(published settled validated), do: 0, else: 1), -row["seq"]}
      end)

    {selected, _} =
      Enum.reduce(rows, {[], 0}, fn row, {acc, used} ->
        size = byte_size(JSON.encode!(row)) + 1

        if byte_size(JSON.encode!(base)) + used + size + 128 <= @budget,
          do: {[row | acc], used + size},
          else: {acc, used}
      end)

    represented = Enum.sum(Enum.map(selected, &Map.get(&1, "occurrences", 1)))

    first_attempt =
      selected
      |> Enum.filter(&(&1["event"] == "activity_lab" and &1["trace"]))
      |> Enum.min_by(& &1["utc_ms"], fn -> nil end)

    base
    |> Map.put("events", Enum.sort_by(selected, & &1["seq"]))
    |> Map.put("missed", max(0, count - represented))
    |> Map.put("oldest_attempt", field(first_attempt, "utc_ms"))
  end

  defp rotate(s, bytes, now) do
    s = expire_predecessor(s, now)

    case File.stat(s.path) do
      {:ok, %{size: size}} -> rotate_current(s, size, bytes, now)
      {:error, :enoent} -> {:ok, %{s | first: nil}}
      error -> error
    end
  end

  defp bounds(nil), do: {nil, nil}

  defp bounds(path) do
    # Stream startup metadata; ignore an incomplete final line after a crash.
    if File.regular?(path) do
      Enum.reduce(File.stream!(path, :line), {nil, nil}, &history_bound/2)
    else
      {nil, nil}
    end
  rescue
    _ -> {nil, nil}
  end

  defp merge_first(nil, sample), do: sample

  defp merge_first(first, sample) do
    oldest = first["oldest_attempt"] || sample["oldest_attempt"]
    Map.put(first, "oldest_attempt", oldest)
  end

  defp field(nil, _), do: nil
  defp field(map, key), do: map[key]
  defp sample_period(nil), do: nil
  defp sample_period(sample), do: div(sample["captured_at_ms"], @period)

  defp history_range(first, last),
    do: %{
      earliest_ms: field(first, "captured_at_ms"),
      latest_ms: field(last, "captured_at_ms"),
      oldest_attempt_ms: field(first, "oldest_attempt")
    }

  defp authority_fault(base, now) do
    cond do
      base[:state] != :armed ->
        %{stage: :authority, reason: base[:state] || :unknown}

      not is_integer(base[:seen_at_ms]) or now - base.seen_at_ms > 2500 ->
        %{stage: :authority, reason: :stale_control_sample}

      true ->
        nil
    end
  end

  defp recorder_fault(replay) do
    cond do
      not is_integer(replay[:heartbeat_ms]) or replay.heartbeat_ms > 3000 ->
        %{stage: :writer, reason: :stale_heartbeat}

      replay[:state] != :recording ->
        %{stage: :recorder, reason: replay[:state] || :unknown}

      true ->
        nil
    end
  end

  defp reader_fault(reader) do
    cond do
      reader[:status] in [
        :decode_failed,
        :unknown_format,
        :sqlite_read_failed,
        :identity_or_schema,
        :range_unavailable,
        :expired_or_missing,
        :coverage_gap,
        :clock_or_recording_boundary,
        :reader_failure,
        :sqlite_busy
      ] ->
        %{stage: :reader, reason: reader.status, page: reader[:refused_page] || reader[:cursor]}

      reader[:status] in [:replay_unavailable, :waiting_baseline, :reconstructing] ->
        %{stage: :reader, reason: reader.status}

      true ->
        nil
    end
  end

  defp scenario_fault(scenario) do
    if scenario[:status] in [:scenario_failure, :scenario_overtaken],
      do: %{stage: :scenario, reason: scenario.status}
  end

  defp inference_fault(session) do
    if session[:status] in [
         :model_busy,
         :model_unavailable,
         :timeout,
         :provider_unavailable,
         :settlement_unavailable,
         :issue_unknown,
         :invalid_schema,
         :unsupported_or_schema,
         :unsupported,
         :disclosure,
         :decode_failed,
         :model_quarantined,
         :model_changed,
         :context_unavailable,
         :context_exceeded
       ],
       do: %{stage: :inference, reason: session.status, wait_ms: session[:oldest_wait_ms]}
  end

  defp presentation_fault(session) do
    cond do
      session[:subscribers] == 0 ->
        %{stage: :presentation, reason: :no_subscriber, inference_failure: false}

      session[:visible_subscribers] == 0 ->
        %{stage: :presentation, reason: :hidden_subscribers, inference_failure: false}

      (session[:awaiting_subscribers] || 0) > 0 ->
        %{
          stage: :presentation,
          reason: :awaiting_visible_render,
          wait_ms: session[:oldest_render_wait_ms],
          inference_failure: false
        }

      true ->
        nil
    end
  end

  defp acquisition_fault(base) do
    rates = base[:rates_per_second] || %{}

    if rates[:mouse_received] == 0 do
      %{stage: :acquisition, reason: :upstream_silence_unknown_cause}
    end
  end

  defp append_rollup(
         s,
         now,
         period,
         %{"boot_id" => boot, "last_seq" => seq, "events" => events} = trace
       ) do
    last_seq = if boot == s.boot, do: s.seq, else: 0
    fresh = Enum.filter(events, &(&1["seq"] > last_seq))

    base =
      trace
      |> Map.take(~w(boot_id last_seq))
      |> Map.merge(%{
        "captured_at_ms" => now,
        "desktop" => compact_snapshot(snapshot()),
        "missed_periods" => if(s.period, do: max(0, period - s.period - 1), else: 0),
        "write_failures" => s.failed,
        "events" => [],
        "missed" => max(0, seq - last_seq)
      })

    record = fit(base, fresh, seq - last_seq)
    write_rollup(s, record, now, period, boot, seq)
  end

  defp append_rollup(_, _, _, _), do: :error

  defp write_rollup(s, record, now, period, boot, seq) do
    line = JSON.encode!(record) <> "\n"

    with true <- byte_size(line) <= @budget,
         {:ok, next} <- rotate(s, byte_size(line), now),
         :ok <- File.write(s.path, line, [:append]) do
      sample = Map.take(record, ~w(boot_id last_seq captured_at_ms oldest_attempt))

      {:ok,
       %{
         next
         | seq: seq,
           boot: boot,
           period: period,
           first: merge_first(next.first, sample),
           last: sample
       }}
    end
  end

  defp expire_predecessor(s, now) do
    old = s.old_first

    if old && now - old["captured_at_ms"] >= @expiry do
      case File.rm(s.path <> ".1") do
        result when result in [:ok, {:error, :enoent}] -> %{s | old_first: nil}
        _ -> s
      end
    else
      s
    end
  end

  defp rotate_current(s, size, bytes, now) do
    if size + bytes > s.max or (s.first && now - s.first["captured_at_ms"] >= @rotate_age) do
      promote_current(s)
    else
      {:ok, s}
    end
  end

  # Windows rename cannot reliably replace an existing destination.
  defp promote_current(s) do
    case File.rm(s.path <> ".1") do
      result when result in [:ok, {:error, :enoent}] ->
        with :ok <- File.rename(s.path, s.path <> ".1"),
             do: {:ok, %{s | old_first: s.first, first: nil}}

      error ->
        error
    end
  end

  defp history_bound(line, {first, last}) do
    case JSON.decode(line) do
      {:ok, %{"captured_at_ms" => n, "boot_id" => id} = sample}
      when is_integer(n) and is_binary(id) ->
        summary = Map.take(sample, ~w(captured_at_ms boot_id last_seq oldest_attempt))
        {merge_first(first, summary), summary}

      _ ->
        {first, last}
    end
  end
end
