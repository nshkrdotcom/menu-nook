defmodule NookDesktop.JarvisHost.SourceManager do
  @moduledoc "Own the configured source worker set under the current BEAM collection authority."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def delegate(gate, key), do: GenServer.call(__MODULE__, {:delegate, gate, key})

  def activate(gate), do: GenServer.call(__MODULE__, {:activate, gate}, 30_000)
  def deactivate, do: GenServer.call(__MODULE__, :deactivate, 30_000)

  def targets, do: GenServer.call(__MODULE__, :targets)
  def status, do: GenServer.call(__MODULE__, :status)
  def process_worker(id), do: GenServer.call(__MODULE__, {:process_worker, id})

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)

    {:ok,
     %{
       grants: Map.get(config, :live_grants, %{}),
       sources: Map.get(config, :sources, %{}),
       workers: %{},
       gate: nil,
       controller: nil,
       controller_ref: nil,
       retry: %{},
       halted: %{}
     }}
  end

  @impl true
  def handle_call({:delegate, gate, {scope, source, stream} = key}, {pid, _}, s) do
    active = match?(%{pid: ^pid}, s.workers[key]) and s.gate == gate

    if Map.has_key?(s.grants, key) and active do
      {:reply, Jarvis.delegate_source(gate, pid, scope, source, stream), s}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:process_worker, id}, _, s) do
    result = Enum.find_value(~w(windows-processes ubuntu-processes), {:error, :unavailable}, fn kind ->
      case s.workers[{"desktop", id, kind}] do
        %{pid: pid} -> {:ok, pid}
        _ -> nil
      end
    end)
    {:reply, result, s}
  end

  def handle_call(:targets, _, s) do
    targets =
      for {key, %{selection: %{"target" => target}}} <- s.sources,
          is_map(target),
          into: %{},
          do: {key, Map.take(target, ~w(distribution root origin application account project_root))}

    {:reply, targets, s}
  end

  def handle_call(:status, _, s) do
    {:reply,
     Map.new(s.sources, fn {key, _} ->
       status =
         case s.workers[key] do
           %{status: status} -> status
           _ -> pending_status(s, key)
         end

       {key, status}
     end), s}
  end

  def handle_call({:activate, gate}, {pid, _}, s) do
    if pid == Process.whereis(H.Collection) do
      s = stop_all(s)
      s = %{s | gate: gate, controller: pid, controller_ref: Process.monitor(pid)}
      {:reply, :ok, Enum.reduce(Map.keys(s.sources), s, &start_worker/2)}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call(:deactivate, {pid, _}, s) do
    if pid == Process.whereis(H.Collection), do: {:reply, :ok, stop_all(s)}, else: {:reply, {:error, :denied}, s}
  end

  @impl true
  def handle_info({:timeout, ref, {:restart_worker, key}}, s) do
    if s.gate && s.retry[key] == ref do
      {:noreply, start_worker(key, %{s | retry: Map.delete(s.retry, key)})}
    else
      {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, %{controller_ref: ref, controller: pid} = s),
    do: {:noreply, stop_all(s)}

  def handle_info({:source_status, pid, key, status}, s) do
    case s.workers[key] do
      %{pid: ^pid} = worker ->
        if H.SourceWorker.status?(status),
          do: {:noreply, put_in(s.workers[key], %{worker | status: status})},
          else: {:noreply, s}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, s) do
    case Enum.find(s.workers, fn {_, w} -> w.ref == ref and w.pid == pid end) do
      {key, _} ->
        next = %{s | workers: Map.delete(s.workers, key)}
        case reason do
          {:shutdown, state} when state in [:capacity, :integrity] ->
            {:noreply, %{next | halted: Map.put(next.halted, key, state)}}
          _ -> {:noreply, retry(key, next)}
        end

      _ ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  defp stop_all(s) do
    for {_, w} <- s.workers do
      # DynamicSupervisor waits for actual child termination. A worker may
      # already have died before its DOWN is processed; either case is closed.
      case DynamicSupervisor.terminate_child(H.SourceSupervisor, w.pid) do
        :ok -> :ok
        {:error, :not_found} -> false = Process.alive?(w.pid)
      end
      Process.demonitor(w.ref, [:flush])
    end

    Enum.each(s.retry, fn {_, timer} -> Process.cancel_timer(timer) end)
    if s.controller_ref, do: Process.demonitor(s.controller_ref, [:flush])
    %{s | workers: %{}, gate: nil, controller: nil, controller_ref: nil, retry: %{}, halted: %{}}
  end

  defp pending_status(s, key) do
    cond do
      is_nil(s.gate) -> :closed
      Map.has_key?(s.halted, key) -> s.halted[key]
      Map.has_key?(s.retry, key) -> :unavailable
      true -> :pending
    end
  end

  defp start_worker(key, s) do
    case s.grants[key] do
      %{capture: spec} ->
        opts = %{manager: self(), gate: s.gate, key: key, source: s.sources[key], spec: spec}

        case DynamicSupervisor.start_child(H.SourceSupervisor, {H.SourceWorker, opts}) do
          {:ok, pid} ->
            put_in(s.workers[key], %{pid: pid, ref: Process.monitor(pid), status: :opening})

          _ ->
            retry(key, s)
        end

      _ ->
        s
    end
  end

  # Deliberate backoff for unavailable external sources. A retry belongs to one
  # enrolled stream and one activation; the supervisor owns child lifetime.
  defp retry(key, s),
    do: put_in(s.retry[key], :erlang.start_timer(5_000, self(), {:restart_worker, key}))
end
