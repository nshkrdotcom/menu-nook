defmodule NookDesktop.CaptureStore do
  @moduledoc "Bounded in-memory dashboard events and subscriptions."
  use GenServer
  alias NookDesktop.CaptureEvent

  @limit 2_000
  @topic "capture:live"

  def start_link(opts),
    do:
      GenServer.start_link(__MODULE__, Keyword.get(opts, :pubsub, NookDesktop.PubSub),
        name: Keyword.get(opts, :name, __MODULE__)
      )

  def ingest(store \\ __MODULE__, batch)
  def ingest(store, events) when is_list(events), do: ingest(store, %{"events" => events})

  def ingest(store, %{"events" => events} = batch) when is_list(events) do
    rows = Enum.flat_map(events, &CaptureEvent.normalize/1)
    position = source_position(batch)

    if position || rows != [],
      do: GenServer.call(store, {:ingest, position, rows}),
      else: :ok
  end

  def snapshot(store \\ __MODULE__), do: GenServer.call(store, :snapshot)
  def clear(store \\ __MODULE__), do: GenServer.call(store, :clear)
  def subscribe(pubsub \\ NookDesktop.PubSub), do: Phoenix.PubSub.subscribe(pubsub, @topic)

  @impl true
  def init(pubsub) do
    generation = revision()

    stats = %{
      total: 0,
      types: %{},
      apps: %{},
      active_app: nil,
      last_input_at: nil,
      missed: 0,
      tray_restarts: 0,
      source_tracked: false,
      generation: generation,
      revision: generation
    }

    broadcast(pubsub, {:capture_clear, stats})
    {:ok, %{pubsub: pubsub, rows: :queue.new(), size: 0, stats: stats, position: nil}}
  end

  @impl true
  def handle_call(:snapshot, _from, state),
    do: {:reply, {:queue.to_list(state.rows), state.stats}, state}

  def handle_call(:clear, _from, state) do
    stats = %{state.stats | revision: revision()}
    broadcast(state.pubsub, {:capture_clear, stats})
    {:reply, :ok, %{state | rows: :queue.new(), size: 0, stats: stats}}
  end

  def handle_call({:ingest, position, rows}, _from, state) do
    state =
      Enum.reduce(rows, track_source(state, position), fn event, state ->
        state = track_sequence(state, event.seq)
        stats = count(state.stats, event)
        queue = :queue.in(event, state.rows)

        {queue, size} =
          if state.size == @limit, do: {:queue.drop(queue), @limit}, else: {queue, state.size + 1}

        %{state | rows: queue, size: size, stats: stats}
      end)

    stats = %{state.stats | revision: revision()}
    broadcast(state.pubsub, {:capture_batch, rows, stats})
    {:reply, :ok, %{state | stats: stats}}
  end

  defp source_position(%{"source" => source, "after_seq" => cursor})
       when is_binary(source) and byte_size(source) in 1..64 and is_integer(cursor) and
              cursor >= 0,
       do: {source, cursor}

  defp source_position(_), do: nil

  defp track_source(state, nil) do
    %{state | position: nil, stats: %{state.stats | source_tracked: false}}
  end

  defp track_source(%{position: {source, _}} = state, {source, cursor}) do
    track_sequence(state, cursor, 0)
  end

  defp track_source(state, position) do
    stats = %{state.stats | source_tracked: true, active_app: nil, last_input_at: nil}
    stats = if state.position, do: %{stats | tray_restarts: stats.tray_restarts + 1}, else: stats
    %{state | position: position, stats: stats}
  end

  defp track_sequence(state, seq, delivered \\ 1)

  defp track_sequence(%{position: {source, previous}} = state, seq, delivered)
       when seq > previous do
    missed = seq - previous - delivered

    %{
      state
      | position: {source, seq},
        stats: %{state.stats | missed: state.stats.missed + missed}
    }
  end

  defp track_sequence(state, _seq, _delivered), do: state

  @impl true
  def format_status(status) do
    Map.merge(status, %{state: :redacted, message: :redacted, log: []})
  end

  defp count(stats, event) do
    stats = %{stats | total: stats.total + 1, types: increment(stats.types, event.type)}
    if event.type == "CLIP", do: stats, else: count_app(stats, event)
  end

  defp count_app(stats, event) do
    app = Map.get(stats.apps, event.app, %{counts: %{}, total: 0})

    app = %{
      counts: increment(app.counts, event.type),
      total: app.total + 1,
      last_seen: event.utc_ms,
      last_seen_boot: event.timestamp
    }

    active_app =
      if event.app != "?" and (event.type == "FOCUS" or is_nil(stats.active_app)),
        do: event.app,
        else: stats.active_app

    last_input_at =
      if event.type in ~w(KEY CLICK WHEEL MOVE) do
        age =
          if is_integer(event.utc_ms),
            do: max(System.system_time(:millisecond) - event.utc_ms, 0),
            else: 0

        observed_at = System.monotonic_time(:millisecond) - age
        max(stats.last_input_at || observed_at, observed_at)
      else
        stats.last_input_at
      end

    %{
      stats
      | apps: Map.put(stats.apps, event.app, app),
        active_app: active_app,
        last_input_at: last_input_at
    }
  end

  defp increment(counts, type), do: Map.update(counts, type, 1, &(&1 + 1))
  defp revision, do: System.unique_integer([:monotonic, :positive])
  defp broadcast(pubsub, message), do: Phoenix.PubSub.broadcast(pubsub, @topic, message)
end
