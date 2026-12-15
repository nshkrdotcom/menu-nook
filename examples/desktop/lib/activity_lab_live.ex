if Mix.target() == :host do
  defmodule NookDesktop.ActivityLabLive do
    @moduledoc "Private, paired review surface. A render never initiates inference."
    use Phoenix.LiveView, layout: false
    alias NookDesktop.JarvisHost, as: H
    alias H.ActivityLab.Session
    @marks ~w(useful wrong unsupported disclosure unclear)

    @impl true
    def mount(_params, _session, socket) do
      Process.flag(:sensitive, true)

      socket =
        assign(socket,
          token: nil,
          view: nil,
          visible: false,
          notice: nil,
          page_title: "Activity Lab"
        )

      if connected?(socket) do
        Process.send_after(self(), :tick, 0)
      end

      {:ok, socket}
    end

    @impl true
    def handle_info(:tick, socket) do
      Process.send_after(self(), :tick, 750)
      {:noreply, refresh(socket)}
    end

    def handle_info(:lab_invalidated, socket), do: {:noreply, clear(socket)}
    def handle_info(_, socket), do: {:noreply, socket}

    defp refresh(%{assigns: %{token: nil}} = socket) do
      with {:ok, %{token: token}, _} <- H.Session.open(),
           :ok <- Session.subscribe(token, socket.assigns.visible) do
        refresh(assign(socket, :token, token))
      else
        _ -> clear(socket)
      end
    catch
      :exit, _ -> clear(socket)
    end

    defp refresh(socket) do
      case Session.snapshot(socket.assigns.token) do
        {:ok, :pending} -> socket
        {:ok, :hidden} -> assign(socket, :view, nil)
        {:ok, view} -> assign(socket, :view, view)
        _ -> clear(socket)
      end
    catch
      :exit, _ -> clear(socket)
    end

    defp clear(socket), do: assign(socket, token: nil, view: nil, notice: nil)

    @impl true
    def handle_event("lab_visibility", %{"visible" => visible}, socket)
        when is_boolean(visible) do
      socket = assign(socket, :visible, visible)
      token = socket.assigns.token

      socket =
        if token && Session.visibility(token, visible) != :ok, do: clear(socket), else: socket

      {:noreply, refresh(socket)}
    catch
      :exit, _ -> {:noreply, clear(socket)}
    end

    def handle_event(
          "rendered",
          %{"run" => run, "frame" => frame, "revision" => revision, "publication" => publication},
          socket
        )
        when is_binary(run) and is_binary(frame) and is_integer(revision) do
      if socket.assigns.token do
        Session.ack(socket.assigns.token, run, frame, revision, publication)
      end

      {:noreply, socket}
    catch
      :exit, _ -> {:noreply, clear(socket)}
    end

    def handle_event("mark", %{"id" => id, "mark" => mark}, socket) when mark in @marks do
      action(socket, fn token -> Session.mark(token, id, String.to_existing_atom(mark)) end)
    end

    def handle_event("live", _, socket), do: action(socket, &Session.live/1)

    def handle_event("playback", %{"from" => from, "to" => to, "seed" => seed}, socket) do
      action(socket, fn token ->
        with {:ok, f, _} <- DateTime.from_iso8601(from),
             {:ok, t, _} <- DateTime.from_iso8601(to),
             {seed, ""} <- Integer.parse(seed) do
          Session.playback(
            token,
            DateTime.to_unix(f, :microsecond),
            DateTime.to_unix(t, :microsecond),
            seed
          )
        else
          _ -> {:error, :invalid_range}
        end
      end)
    end

    def handle_event(_, _, socket), do: {:noreply, socket}

    defp action(%{assigns: %{token: nil}} = socket, _), do: {:noreply, clear(socket)}

    defp action(socket, fun) do
      case fun.(socket.assigns.token) do
        :ok -> {:noreply, refresh(assign(socket, :notice, nil))}
        {:error, reason} -> {:noreply, assign(socket, :notice, reason)}
      end
    catch
      :exit, _ -> {:noreply, clear(socket)}
    end

    defp label(nil), do: "unknown"

    defp label(value) when is_atom(value),
      do: value |> Atom.to_string() |> String.replace("_", " ")

    defp label(value) when is_binary(value), do: String.replace(value, "_", " ")
    defp label(value) when is_integer(value) or is_float(value), do: to_string(value)
    defp label(value), do: inspect(value, limit: 20, printable_limit: 320)

    defp time(us) when is_integer(us) do
      case DateTime.from_unix(us, :microsecond) do
        {:ok, dt} ->
          Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S") <>
            "." <> String.pad_leading(Integer.to_string(Integer.mod(us, 1_000_000)), 6, "0")

        _ ->
          "unknown"
      end
    end

    defp time(_), do: "unknown"

    defp evidence_label(%{kind: :movement} = row) do
      "#{row.count} movement reports; #{label(row.first_position)} to #{label(row.last_position)}; displacement #{label(row.displacement)}; bounds #{label(row.bounds)}"
    end

    defp evidence_label(%{kind: :mouse} = row) do
      "flags #{row.flags}; buttons #{row.buttons}; wheel #{row.wheel}; delta #{row.dx},#{row.dy}; position #{if(row.valid == 0, do: "unknown", else: "#{row.x},#{row.y}")}"
    end

    defp evidence_label(%{kind: kind} = row) when kind in [:focus, :window, :baseline_window] do
      "#{row[:app] || "unknown application"} / #{row[:title] || "unknown title"}; #{label(row[:status])}; " <>
        "#{window_event(row[:event])}; style #{label(row[:visibility])}; placement #{label(row[:placement])}; " <>
        "DWM cloak flags #{label(row[:cloak])}; bounds #{label(row[:geometry])}; monitor #{label(row[:monitor])}; " <>
        "window DPI #{label(row[:dpi])}; metadata observed #{time(row[:observed_us])}"
    end

    defp evidence_label(%{kind: :display_monitor} = row), do: monitor_label(row)
    defp evidence_label(%{kind: :display_end} = row), do: "Enumeration #{label(row.status)}; #{label(hd(row.geometry))} monitor observations"

    defp evidence_label(%{kind: :gap} = row),
      do: "Coverage: #{label(row[:reason])}; #{label(row[:count])} known missing/excluded"

    defp evidence_label(%{kind: kind} = row)
         when kind in [
                :edit,
                :composition,
                :key,
                :navigation,
                :submit,
                :cancel,
                :response,
                :interruption,
                :resume
              ] do
      "#{row[:document] || "fictional document"}; #{label(row[:operation] || row[:response] || row[:key])} #{row[:text] || ""}"
    end

    defp evidence_label(row), do: label(row.kind)

    defp monitor_label(row), do: "#{label(row.status)}; screen #{label(row.geometry)}; work area #{label(row.monitor)}; reported monitor DPI #{label(row.dpi)}; observed #{time(row.observed_us)}"

    defp window_event(event) do
      case event do
        3 -> "foreground"
        0x0016 -> "minimize notification"
        0x0017 -> "restore notification"
        0x8000 -> "create notification"
        0x8001 -> "destroy notification"
        0x8002 -> "show notification"
        0x8003 -> "hide notification"
        0x800B -> "location notification"
        0x800C -> "name notification"
        0x8017 -> "cloak notification"
        0x8018 -> "uncloak notification"
        0x10001 -> "baseline window"
        0x10007 -> "baseline foreground"
        _ -> "window observation"
      end
    end

    defp evidence_id(row), do: "#{row.recording}:#{row.seq}–#{Map.get(row, :last_seq, row.seq)}"

    defp duration(entry, start, finish) do
      if is_integer(entry[start]) and is_integer(entry[finish]),
        do: "#{max(0, entry[finish] - entry[start])} ms",
        else: "not issued"
    end

    @impl true
    def render(assigns) do
      assigns = assign(assigns, :marks, @marks)

      ~H"""
      <main class="activity-lab">
        <header class="heading"><div class="identity"><span class="brand">Menu Nook / Jarvis</span><h1>Activity Lab</h1></div><a href="/jarvis">Private console</a></header>
        <p>Local experiment only. Real mouse and window observations; fictional typing only. No task memory or export.</p>
        <div id="lab-viewport" phx-hook="ActivityLabRevision" data-frame={if @view, do: @view.frame}>
        <section :if={!@view} id="lab-unavailable" role="status">
          <h2>Waiting for authorization</h2><p>No private evidence is delivered until the current unlocked, armed desktop binding is verified.</p>
        </section>
        <div :if={@view} id="lab-view" data-run={@view.run} data-revision={@view.revision} data-mode={@view.mode}>
          <section id="lab-now">
            <h2>Now</h2>
            <dl class="metrics">
              <div><dt>Mode</dt><dd>{label(@view.mode)}</dd></div>
              <div><dt>Status</dt><dd>{label(@view.status)}</dd></div>
              <div :if={@view.playback_end} id="lab-playback-outcome"><dt>Playback outcome</dt><dd data-outcome={@view.playback_end}>{label(@view.playback_end)}</dd></div>
              <div><dt>Native state</dt><dd>{label(@view.health[:state])}</dd></div>
              <div><dt>Recorder</dt><dd>{label(get_in(@view.health, [:replay, :state]))}</dd></div>
              <div><dt>Reader</dt><dd>{label(@view.reader[:status])}</dd></div>
              <div><dt>Baseline</dt><dd>{label(@view.reader[:baseline])}</dd></div>
              <div><dt>Scenario</dt><dd>{label(@view.scenario[:status])}</dd></div>
              <div><dt>Pending / running</dt><dd>{length(@view.pending)} / {if @view.running, do: 1, else: 0}</dd></div>
              <div><dt>Measured / simulated read</dt><dd>{@view.counts[:measured_read] || 0} / {@view.counts[:simulated_read] || 0}</dd></div>
            </dl>
            <p>Latest measured focus observation (not a current-window guarantee): {case Enum.find(Enum.reverse(@view.timeline), &(&1.kind == :focus)) do nil -> "unknown"; row -> evidence_label(row) end}</p>
            <section id="lab-display-layout" data-status={@view.reader[:display_status]} data-count={length(@view.reader[:display_layout] || [])}>
              <h3>Last observed display layout</h3>
              <p>{label(@view.reader[:display_status])}. Screen/work area use screen coordinates; this is a retained observation, not a current topology guarantee. Style visibility does not prove a window was unobscured.</p>
              <ul :if={@view.reader[:display_status] in [:complete, :last_observed]}>
                <li :for={monitor <- @view.reader[:display_layout] || []}>{monitor_label(monitor)}</li>
              </ul>
            </section>
            <p id="lab-retained-span">Retained page timestamps: {time(@view.reader[:earliest_us])} – {time(@view.reader[:latest_us])} UTC. This span may contain gaps.</p>
            <p :if={@view.from_us}>Selected range: {time(@view.from_us)} – {time(@view.to_us)} UTC (1x).</p>
            <form phx-submit="playback" id="lab-playback-form">
              <label>From (UTC ISO 8601) <input name="from" placeholder="2026-01-01T12:00:00Z" required maxlength="40" /></label>
              <label>To (UTC ISO 8601) <input name="to" placeholder="2026-01-01T12:01:00Z" required maxlength="40" /></label>
              <label>Fictional seed <input name="seed" type="number" value={@view.seed} min="0" max="2147483647" required /></label>
              <button type="submit">Play retained range at 1x</button><button type="button" phx-click="live">Return to live / clear review</button>
            </form>
            <p class="hint">Playback is limited to one hour of retained coverage. Stops at unknown loss or recording/clock boundaries; known exclusions remain explicit. The native writer continues independently.</p>
            <p :if={@notice} role="status">{label(@notice)}</p>
          </section>
          <section id="lab-timeline">
            <h2>Timeline</h2><p>Latest 128 retained observations or movement spans, independent of model batching. UTC display order, not causal order. Measured and simulated sources are independent.</p>
            <div class="lab-table"><table><thead><tr><th>UTC</th><th>Origin</th><th>Kind</th><th>Observation</th><th>Source range</th></tr></thead>
              <tbody><tr :for={row <- @view.timeline}><td>{time(row.utc_us)}</td><td data-origin={row.origin}>{label(row.origin)}</td><td>{label(row.kind)}</td><td>{evidence_label(row)}</td><td>{evidence_id(row)}</td></tr></tbody>
            </table></div>
            <details :if={@view.omissions != []}><summary>Omitted ranges ({length(@view.omissions)})</summary>
              <p :for={row <- @view.omissions}>{label(row.origin)} {row.recording} #{row.first_seq}–{row.last_seq}: {label(row.reason)} ({time(row.first_us)} – {time(row.last_us)})</p>
            </details>
            <p :if={@view.timeline == []}>No current observations. Check source health before interpreting silence.</p>
          </section>
          <section id="lab-interpretation">
            <h2>Interpretation</h2>
            <p>Only validated results are visible. Rejected output is never rendered. Review marks expire with the result.</p>
            <p>Cursor-only intervals remain measured context and are not sent to the model. They are counted separately from pressure evictions. Inference prioritizes actual interactions and fictional terminal evidence.</p>
            <dl class="metrics" id="lab-inference-coverage">
              <div><dt>Candidates: transitions / interactions / motion (before coalescing)</dt><dd>{@view.counts[:candidate_transition] || 0} / {@view.counts[:candidate_interaction] || 0} / {@view.counts[:candidate_motion] || 0}</dd></div>
              <div><dt>Known excluded measured ranges / reports</dt><dd>{@view.counts[:known_exclusion_markers] || 0} / {@view.counts[:known_exclusion_reports] || 0}</dd></div>
              <div><dt>Measured motion kept as context: intervals / reduced rows / reports</dt><dd>{@view.counts[:motion_context_intervals] || 0} / {@view.counts[:motion_context_rows] || 0} / {@view.counts[:motion_context_reports] || 0}</dd></div>
              <div><dt>Measured material rows: candidate / reserved / published / evicted</dt><dd>{@view.counts[:candidate_measured_rows] || 0} / {@view.counts[:reserved_measured_rows] || 0} / {@view.counts[:published_measured_rows] || 0} / {@view.counts[:evicted_measured_rows] || 0}</dd></div>
              <div><dt>Fictional material rows: candidate / reserved / published / evicted</dt><dd>{@view.counts[:candidate_simulated_rows] || 0} / {@view.counts[:reserved_simulated_rows] || 0} / {@view.counts[:published_simulated_rows] || 0} / {@view.counts[:evicted_simulated_rows] || 0}</dd></div>
              <div><dt>Material rows: candidate / reserved / published / evicted</dt><dd>{@view.counts[:candidate_material_rows] || 0} / {@view.counts[:reserved_material_rows] || 0} / {@view.counts[:published_material_rows] || 0} / {@view.counts[:evicted_material_rows] || 0}</dd></div>
              <div><dt>Unpublished material: reserved / not issued</dt><dd>{@view.counts[:unpublished_reserved_material_rows] || 0} / {@view.counts[:unissued_material_rows] || 0}</dd></div>
              <div><dt>Reserved eligible refs: offered / withheld</dt><dd>{@view.counts[:reserved_scope_offered] || 0} / {@view.counts[:reserved_scope_withheld] || 0}</dd></div>
              <div><dt>Published refs: offered / withheld / cited</dt><dd>{@view.counts[:published_scope_offered] || 0} / {@view.counts[:published_scope_withheld] || 0} / {@view.counts[:published_cited_refs] || 0}</dd></div>
              <div><dt>Terminal pairs: candidate / recovered by merge / reserved / published</dt><dd>{@view.counts[:candidate_completion_pairs] || 0} / {@view.counts[:coalesced_completion_pairs] || 0} / {@view.counts[:reserved_completion_pairs] || 0} / {@view.counts[:published_completion_pairs] || 0}</dd></div>
              <div><dt>Unpublished terminal pairs: evicted / reserved / not issued</dt><dd>{@view.counts[:evicted_completion_pairs] || 0} / {@view.counts[:unpublished_reserved_completion_pairs] || 0} / {@view.counts[:unissued_completion_pairs] || 0}</dd></div>
              <div><dt>Latest paired outcomes in published scope: offered / matched</dt><dd>{@view.counts[:published_latest_terminal_offered] || 0} / {@view.counts[:published_latest_terminal_matched] || 0}</dd></div>
              <div><dt>Published completed-stage / observed-outcome claims</dt><dd>{@view.counts[:published_completed_claims] || 0} / {@view.counts[:published_observed_outcomes] || 0}</dd></div>
              <div><dt>Measured boundaries that did not interrupt fictional work</dt><dd>{@view.counts[:measured_boundary_deferrals] || 0}</dd></div>
              <div><dt>Measured candidates / reserved / published / evicted</dt><dd>{@view.counts[:candidate_measured] || 0} / {@view.counts[:reserved_measured] || 0} / {@view.counts[:published_measured] || 0} / {@view.counts[:evicted_measured] || 0}</dd></div>
              <div><dt>Fictional candidates / reserved / published / evicted</dt><dd>{@view.counts[:candidate_simulated] || 0} / {@view.counts[:reserved_simulated] || 0} / {@view.counts[:published_simulated] || 0} / {@view.counts[:evicted_simulated] || 0}</dd></div>
              <div><dt>Published transitions / interactions / motion</dt><dd>{@view.counts[:published_transition] || 0} / {@view.counts[:published_interaction] || 0} / {@view.counts[:published_motion] || 0}</dd></div>
              <div><dt>Published with supported claims / abstentions</dt><dd>{@view.counts[:published_with_claims] || 0} / {@view.counts[:published_abstention] || 0}</dd></div>
              <div><dt>Missed transitions / interactions / motion</dt><dd>{@view.counts[:evicted_transition] || 0} / {@view.counts[:evicted_interaction] || 0} / {@view.counts[:evicted_motion] || 0}</dd></div>
            </dl>
            <p>Row counts are reduced observations, not raw event totals. A published packet does not mean all its rows were cited or understood. Known excluded measured context remains visible in the timeline; fictional-only work can remain open across those markers without measured citations.</p>
            <p :if={@view.running}>Reserved interval {@view.running.id}: {@view.running.selected} observations, {@view.running.bytes} evidence bytes.</p>
            <p :for={interval <- @view.pending}>Pending {interval.id}: {interval.selected} observations, {label(interval.evidence_class)}, {label(interval.reason)}.</p>
            <article :for={entry <- @view.history} id={"lab-result-" <> entry.id} class="lab-result" data-publication={if entry.answer, do: entry.id}>
              <h3>{label(entry.status)} · {entry.id}</h3>
              <p>{entry.selected} selected observations · {label(entry.evidence_class)} · {entry.bytes} bytes · close {label(entry.reason)} · queue {duration(entry, :sealed_at, :issued_at)} · provider {duration(entry, :provider_issued_at, :provider_returned_at)} · model/settlement {duration(entry, :issued_at, :settled_at)}</p>
              <p :for={range <- entry.ranges}>{label(range.origin)} #{range.first_seq}–{range.last_seq} ({time(range.first_us)} – {time(range.last_us)})</p>
              <div :for={result <- if(entry.answer, do: entry.answer.interpretations, else: [])}>
                <h4>{label(result["subject"])} (experimental)</h4>
                <dl class="lab-claims"><div :for={field <- ~w(activity stage outcome objective change next_question)}><dt>{label(field)}</dt><dd>{label(result[field])} <small>{Enum.join(result["support"][field], ", ")}</small></dd></div></dl>
                <p>Uncertainty: {Enum.map_join(result["uncertainty"], ", ", &label/1)}</p>
                <p :for={scope <- List.wrap(get_in(entry.answer, [:evidence_scope, result["subject"]]))}>
                  Subject scope: {length(scope.included)} eligible observations offered to the model;
                  {length(scope.excluded)} other-subject observations retained for review but not interpreted.
                  <span :if={scope.excluded != []}>Outside scope: {Enum.join(scope.excluded, ", ")}.</span>
                </p>
              </div>
              <p :for={fact <- Jarvis.Core.ActivityLab.terminal_facts(entry.evidence)}>Observed fictional response (direct evidence, not model interpretation): {label(fact.observed)} · submit {fact.submit}, response {fact.response}.</p>
              <p :for={{story, expectation} <- entry.expectation || []}>Fictional story {story} (planned full story, evaluation only; some events may be outside this packet): {expectation}</p>
              <details :if={entry.evidence != []}><summary>Selected supporting observations ({length(entry.evidence)})</summary>
                <p :for={{ref, row} <- entry.evidence}><b>{ref}</b> {label(row.origin)} {time(row.utc_us)} {evidence_id(row)} — {evidence_label(row)}</p>
              </details>
              <p :if={entry.status == :published and !entry.answer}>Supporting context expired; semantic detail removed.</p>
              <div :if={entry.answer} role="group" aria-label="Review result">
                <button :for={mark <- @marks} type="button" phx-click="mark" phx-value-id={entry.id} phx-value-mark={mark} aria-pressed={to_string(entry.mark == String.to_existing_atom(mark))}>{label(mark)}</button>
              </div>
            </article>
            <p :if={@view.history == []}>No settled intervals.</p>
          </section>
          <section id="lab-health">
            <h2>Health</h2><p>First supported blocked boundary: {label(@view.health[:first_blocked])}</p>
            <p>Unknown upstream activity is not a known failure. Browser visibility does not determine model success.</p>
            <dl :for={{name, group} <- Enum.sort(@view.health)} class="lab-health"><dt>{label(name)}</dt><dd>{label(group)}</dd></dl>
          </section>
        </div>
        </div>
      </main>
      """
    end
  end
end
