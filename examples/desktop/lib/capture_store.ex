defmodule NookDesktop.CaptureStore do
  use GenServer
  alias NookDesktop.CaptureEvent

  @limit 2_000
  @topic "capture:live"

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  def ingest(events), do: GenServer.call(__MODULE__, {:ingest, events})
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)
  def clear, do: GenServer.call(__MODULE__, :clear)
  def subscribe, do: Phoenix.PubSub.subscribe(NookDesktop.PubSub, @topic)

  @impl true
  def init(:ok) do
    stats = %{total: 0, types: %{}, apps: %{}, active_app: nil, revision: revision()}
    {:ok, %{rows: :queue.new(), size: 0, stats: stats}}
  end

  @impl true
  def handle_call(:snapshot, _from, state),
    do: {:reply, {:queue.to_list(state.rows), state.stats}, state}

  def handle_call(:clear, _from, state) do
    stats = %{state.stats | revision: revision()}
    broadcast({:capture_clear, stats})
    {:reply, :ok, %{state | rows: :queue.new(), size: 0, stats: stats}}
  end

  def handle_call({:ingest, events}, _from, state) do
    {rows, state} =
      Enum.map_reduce(events, state, fn raw, state ->
        event = CaptureEvent.normalize(raw, state.stats.total + 1)
        stats = count(state.stats, event)
        queue = :queue.in(event, state.rows)

        {queue, size} =
          if state.size == @limit, do: {:queue.drop(queue), @limit}, else: {queue, state.size + 1}

        {event, %{state | rows: queue, size: size, stats: stats}}
      end)

    stats = %{state.stats | revision: revision()}
    broadcast({:capture_batch, rows, stats})
    {:reply, :ok, %{state | stats: stats}}
  end

  defp count(stats, event) do
    app = Map.get(stats.apps, event.app, %{counts: %{}, total: 0, last_seen: nil})

    app = %{
      counts: increment(app.counts, event.type),
      total: app.total + 1,
      last_seen: event.timestamp
    }

    active_app =
      if event.type == "FOCUS" && event.app != "?", do: event.app, else: stats.active_app

    %{
      stats
      | total: stats.total + 1,
        types: increment(stats.types, event.type),
        apps: Map.put(stats.apps, event.app, app),
        active_app: active_app
    }
  end

  defp increment(counts, type), do: Map.update(counts, type, 1, &(&1 + 1))
  defp revision, do: System.unique_integer([:monotonic, :positive])
  defp broadcast(message), do: Phoenix.PubSub.broadcast(NookDesktop.PubSub, @topic, message)
end
