defmodule NookDesktop.JarvisHost.Activity do
  @moduledoc "Bounded one-at-a-time native poll; canonical generations never reuse wire counters."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, [Jarvis, Jarvis.Host.Activity]}
  @server NookDesktop.Jarvis
  @source "desktop"

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def pin(id), do: GenServer.call(__MODULE__, {:pin, id}, 10_000)
  def status, do: GenServer.call(__MODULE__, :status, 10_000)
  def pause, do: GenServer.call(__MODULE__, :pause, 10_000)
  def resume, do: GenServer.call(__MODULE__, :resume, 10_000)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    key = H.id() <> H.id()
    if config.helper do
      :ok = Jarvis.pause(@server)
      :ok = H.Session.invalidate_previews()
      :ok = File.write(Path.join(config.dir, "wire.key"), key)
    end
    Process.send_after(self(), :poll, 0)
    {:ok, %{config: config, key: key, session: H.id(), wire_seq: 0, generation: nil,
      seq: 0, frame: nil, pin: nil, host_paused: false, transport_paused: not is_nil(config.helper), live: false}}
  end

  @impl true
  def handle_call(:status, _, s), do: {:reply, Map.take(s, [:pin, :live, :host_paused, :transport_paused]), s}
  def handle_call({:pin, id}, _, s) do
    if is_nil(id) or id in H.Registry.ids() do
      {:reply, :ok, %{disconnect(s) | pin: id}}
    else
      {:reply, {:error, :unknown_project}, s}
    end
  end
  def handle_call(:pause, _, s) do
    result = Jarvis.pause(@server)
    H.Session.invalidate_previews()
    {:reply, result, %{disconnect(s) | host_paused: true}}
  end
  def handle_call(:resume, _, s) do
    if s.transport_paused do
      {:reply, {:error, :native_pause_or_disconnect}, s}
    else
      {:reply, Jarvis.resume(@server), %{disconnect(s) | host_paused: false}}
    end
  end

  @impl true
  def handle_info(:poll, s) do
    next = if s.config.helper, do: poll(s), else: s
    Process.send_after(self(), :poll, 2_000)
    {:noreply, next}
  end

  defp poll(s) do
    seq = s.wire_seq + 1
    reminder = pending(s)
    started = System.monotonic_time(:millisecond)
    request = H.Wire.request(s.key, s.session, seq, if(s.frame, do: s.frame.boot, else: nil), reminder)
    s = %{s | wire_seq: seq}
    with {:ok, raw} <- H.Process.run(s.config.helper, ["--jarvis-exchange"], input: request, timeout: 2_500),
         {:ok, frame} <- H.Wire.response(s.key, s.session, seq, raw),
         true <- System.monotonic_time(:millisecond) - started <= 3_000,
         true <- is_nil(frame.accepted) or frame.accepted == reminder,
         true <- fresh?(s.frame, frame) do
      apply_frame(s, frame, reminder)
    else
      _ -> lost(s)
    end
  end

  defp pending(%{live: true, host_paused: false, transport_paused: false}) do
    case Jarvis.outbox(@server) do
      {:ok, events} -> Enum.find_value(events, fn e -> if e["delivery"] == "pending", do: e["id"] end)
      _ -> nil
    end
  end
  defp pending(_), do: nil

  def fresh?(nil, _), do: true
  def fresh?(%{boot: boot, revision: old} = a, %{boot: boot, revision: new} = b),
    do: new > old or (new == old and {a.state, a.engaged, a.paused} == {b.state, b.engaged, b.paused})
  def fresh?(_, _), do: true

  defp lost(s) do
    H.Session.clear_offer()
    s = disconnect(s)
    if s.live do
      Jarvis.pause(@server)
      H.Session.invalidate_previews()
      %{s | live: false, transport_paused: true}
    else
      %{s | live: false}
    end
  end

  defp apply_frame(s, f, reminder) do
    # A new boot (including native pause/resume) invalidates previously granted
    # authority even if the paused interval was missed by the host.
    changed_boot = not is_nil(s.frame) and s.frame.boot != f.boot
    gap = not is_nil(s.frame) and s.frame.boot == f.boot and f.revision > s.frame.revision + 1
    s = if changed_boot or gap, do: disconnect(s), else: s
    if changed_boot do
      Jarvis.pause(@server)
      H.Session.invalidate_previews()
      H.Session.clear_offer()
    end
    if f.paused do
      H.Session.clear_offer()
      if not s.transport_paused do
        Jarvis.pause(@server)
        H.Session.invalidate_previews()
      end
      %{disconnect(s) | frame: f, live: true, transport_paused: true}
    else
      if f.pair, do: H.Session.offer(f.pair, f.pair_ms), else: H.Session.clear_offer()
      if (s.transport_paused or changed_boot) and not s.host_paused, do: Jarvis.resume(@server)
      if not is_nil(reminder) and f.accepted == reminder and not s.host_paused,
        do: Jarvis.acknowledge_notification(@server, reminder, "delivered_to_host")
      s = %{s | live: true, transport_paused: false}
      s = if s.host_paused, do: s, else: translate(s, f)
      %{s | frame: f}
    end
  end

  defp translate(%{generation: nil} = s, f) do
    with {:ok, generation} <- Jarvis.connect_source(@server, @source),
         {:ok, batch} <- Jarvis.Host.Activity.seed(@source, generation, f.state, s.pin, f.engaged),
         :ok <- Jarvis.ingest_batch(@server, batch) do
      %{s | generation: generation, seq: 3}
    else
      _ -> s
    end
  end
  defp translate(s, f) do
    # Send ordered session/workspace/activity on changes, heartbeat otherwise.
    # Lock clears workspace attribution in the reducer; seed it again on unlock.
    values = if s.frame && {s.frame.state, s.frame.engaged} == {f.state, f.engaged},
      do: [{:heartbeat, %{}}],
      else: [{:session, %{state: f.state}}, {:workspace, %{project_id: s.pin}}, {:activity, %{engaged: f.engaged}}]
    batch = values |> Enum.with_index(s.seq + 1) |> Enum.map(fn {{kind, data}, sequence} ->
      struct!(Jarvis.Observation, source_id: @source, generation: s.generation, sequence: sequence, kind: kind, data: data)
    end)
    case Jarvis.ingest_batch(@server, batch) do
      :ok -> %{s | seq: s.seq + length(batch)}
      _ -> disconnect(s)
    end
  end

  defp disconnect(%{generation: nil} = s), do: s
  defp disconnect(s) do
    Jarvis.disconnect_source(@server, @source, s.generation)
    %{s | generation: nil, seq: 0}
  end
end
