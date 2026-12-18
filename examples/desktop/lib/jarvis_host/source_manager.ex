defmodule NookDesktop.JarvisHost.SourceManager do
  @moduledoc "Own the configured source worker set under the current BEAM collection authority."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def delegate(gate, key), do: GenServer.call(__MODULE__, {:delegate, gate, key})

  def activate(gate, boot, epoch), do: GenServer.cast(__MODULE__, {:activate, self(), gate, boot, epoch})
  def deactivate, do: GenServer.cast(__MODULE__, {:deactivate, self()})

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
       binding: nil,
       controller: nil,
       controller_ref: nil,
       retry: %{}
     }}
  end

  @impl true
  def handle_call({:delegate, gate, {scope, source, stream} = key}, {pid, _}, s) do
    active = match?(%{pid: ^pid}, s.workers[key]) and match?({^gate, _, _}, s.binding)

    if Map.has_key?(s.grants, key) and active and gate == H.ProfileOwner.instance() do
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

  @impl true
  def handle_cast({:activate, pid, gate, boot, epoch}, s) do
    if pid == Process.whereis(H.Collection) and gate == H.ProfileOwner.instance() do
      s = stop_all(s)
      {:noreply, ensure_workers(%{s | binding: {gate, boot, epoch}, controller: pid, controller_ref: Process.monitor(pid)})}
    else
      {:noreply, s}
    end
  end
  def handle_cast({:deactivate, pid}, s) do
    {:noreply, if(pid == Process.whereis(H.Collection), do: stop_all(s), else: s)}
  end

  @impl true
  def handle_info(:restart_workers, s), do: {:noreply, ensure_workers(s)}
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

  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    case Enum.find(s.workers, fn {_, w} -> w.ref == ref and w.pid == pid end) do
      {key, _} ->
        Process.send_after(self(), :restart_workers, 5_000)
        {:noreply,
         %{s | workers: Map.delete(s.workers, key), retry: Map.put(s.retry, key, now() + 5_000)}}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  defp now, do: System.monotonic_time(:millisecond)
  defp stop_all(s) do
    for {_, w} <- s.workers do
      Process.demonitor(w.ref, [:flush])
      # Termination is outside acquisition; Gate has already revoked leases.
      Process.exit(w.pid, :shutdown)
    end

    if s.controller_ref, do: Process.demonitor(s.controller_ref, [:flush])
    %{s | workers: %{}, binding: nil, controller: nil, controller_ref: nil, retry: %{}}
  end

  defp ensure_workers(%{binding: nil} = s), do: s

  defp ensure_workers(%{binding: {gate, boot, epoch}} = s) do
    Enum.reduce(s.sources, s, fn {key, source}, acc ->
      grant = acc.grants[key]

      if is_map(grant) and not Map.has_key?(acc.workers, key) and
           Map.get(acc.retry, key, now()) <= now() do
        opts = %{
          manager: self(),
          gate: gate,
          key: key,
          boot: boot,
          epoch: epoch,
          source: source,
          spec: grant.capture
        }

        start_worker(opts, acc, key)
      else
        acc
      end
    end)
  end

  defp pending_status(s, key) do
    cond do
      is_nil(s.binding) -> :closed
      Map.has_key?(s.retry, key) -> :unavailable
      true -> :pending
    end
  end

  defp start_worker(opts, acc, key) do
    case DynamicSupervisor.start_child(H.SourceSupervisor, {H.SourceWorker, opts}) do
      {:ok, pid} ->
        put_in(acc.workers[key], %{pid: pid, ref: Process.monitor(pid), status: :opening})

      _ ->
        Process.send_after(self(), :restart_workers, 5_001)
        put_in(acc.retry[key], now() + 5_000)
    end
  end
end
