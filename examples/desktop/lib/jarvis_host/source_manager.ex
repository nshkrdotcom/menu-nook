defmodule NookDesktop.JarvisHost.SourceManager do
  @moduledoc "Own the configured source worker set under the current native arm binding."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def delegate(gate, key), do: GenServer.call(__MODULE__, {:delegate, gate, key})

  def observe(frame, gate, transport \\ nil),
    do: GenServer.cast(__MODULE__, {:observe, self(), frame, gate, transport})

  def targets, do: GenServer.call(__MODULE__, :targets)
  def status, do: GenServer.call(__MODULE__, :status)
  def guest_health, do: GenServer.call(__MODULE__, :guest_health)
  def editor_authority(id), do: GenServer.call(__MODULE__, {:editor_authority, id})
  def editor_reader(id), do: GenServer.call(__MODULE__, {:editor_reader, id})
  def process_worker(id), do: GenServer.call(__MODULE__, {:process_worker, id})

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :sweep, 250)

    {:ok,
     %{
       grants: Map.get(config, :live_grants, %{}),
       sources: Map.get(config, :sources, %{}),
       workers: %{},
       guest_health: %{},
       binding: nil,
       deadline: nil,
       retry: %{},
       transport: nil
     }}
  end

  @impl true
  def handle_call({:delegate, gate, {scope, source, stream} = key}, {pid, _}, s) do
    s = expire(s)
    active = match?(%{pid: ^pid}, s.workers[key]) and match?({^gate, _, _}, s.binding)
    manual = match?(%{reader: ^pid}, s.grants[key]) and not Map.has_key?(s.sources, key)

    if Map.has_key?(s.grants, key) and (active or manual) and gate == H.ProfileOwner.instance() do
      {:reply, Jarvis.delegate_source(gate, pid, scope, source, stream), s}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({kind, id}, {pid, _}, s) when kind in [:editor_authority, :editor_reader] do
    s = expire(s)
    key = {"desktop", id, "editor"}

    result =
      if (pid == Process.whereis(H.EditorRelay) and s.binding) &&
           match?(%{adapter: H.EditorSource}, s.sources[key]) do
        case {kind, s.transport, s.workers[key]} do
          {:editor_authority, %{key: secret}, %{pid: _}} -> {:ok, s.binding, secret}
          {:editor_reader, _, %{pid: reader}} -> {:ok, s.binding, reader}
          _ -> {:error, :denied}
        end
      else
        {:error, :denied}
      end

    {:reply, result, s}
  end

  def handle_call({:process_worker, id}, _, s) do
    s = expire(s)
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
      for {key, %{selection: %{"target" => target} = selection} = source} <- s.sources,
          is_map(target),
          into: %{},
          do: {key, Map.put(Map.take(target, ~w(distribution root origin application account project_root)), "collection_mode",
            if(selection["kind"] == "ubuntu-files",
              do: H.GuestFiles.mode(selection, source.config), else: :host))}

    {:reply, targets, s}
  end

  def handle_call(:guest_health, _, s) do
    s = expire(s)
    {:reply, s.guest_health, s}
  end

  def handle_call(:status, _, s) do
    s = expire(s)

    {:reply,
     Map.new(s.sources, fn {key, _} ->
       status =
         case s.workers[key] do
           %{status: status} -> status
           _ -> pending_status(s)
         end

       {key, status}
     end), s}
  end

  @impl true
  def handle_cast({:observe, native, frame, gate, transport}, s) do
    if native == Process.whereis(H.Activity) do
      case frame do
        %{state: :armed, boot: boot, epoch: epoch} ->
          binding = {gate, boot, epoch}
          s = apply_binding(s, binding)

          {:noreply,
           ensure_workers(%{s | binding: binding, deadline: now() + 2_000, transport: transport})}

        _ ->
          {:noreply, stop_all(s)}
      end
    else
      {:noreply, s}
    end
  end

  @impl true
  def handle_info(:sweep, s) do
    Process.send_after(self(), :sweep, 250)
    {:noreply, s |> expire() |> ensure_workers()}
  end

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

  def handle_info({:guest_status, pid, key, health}, s) do
    case s.workers[key] do
      %{pid: ^pid} -> {:noreply, put_in(s.guest_health[key], guest_sample(health))}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, s) do
    case Enum.find(s.workers, fn {_, w} -> w.ref == ref and w.pid == pid end) do
      {key, _} ->
        {:noreply,
         %{s | workers: Map.delete(s.workers, key), guest_health: Map.delete(s.guest_health, key), retry: Map.put(s.retry, key, now() + 1_000)}}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  defp guest_sample(%{"version" => 1, "state" => state, "pending" => pending,
                      "inventory" => inventory, "last_scan_us" => scan, "issue" => issue})
       when state in ~w(ready degraded) and is_integer(pending) and pending in 0..50_000 and
              is_integer(inventory) and inventory in 0..200_000 and
              (is_nil(scan) or (is_integer(scan) and scan >= 0)) do
    %{state: state, pending: pending, inventory: inventory, last_scan_us: scan,
      issue: if(issue in [nil, "overflow", "incomplete", "deferred-overflow", "queue_pressure",
                         "file_limit", "entry_limit", "depth_limit", "scan_timeout"], do: issue, else: "unknown"),
      sampled_ms: System.system_time(:millisecond)}
  end

  defp guest_sample(_), do: %{state: "unavailable"}

  defp now, do: System.monotonic_time(:millisecond)
  defp expire(%{binding: nil} = s), do: s

  defp expire(%{binding: {gate, _, _}} = s) do
    if now() >= s.deadline or not Process.alive?(gate) or is_nil(Process.whereis(H.Activity)),
      do: stop_all(s),
      else: s
  end

  defp stop_all(s) do
    for {_, w} <- s.workers do
      Process.demonitor(w.ref, [:flush])
      # Termination is outside acquisition; Gate has already revoked leases.
      Process.exit(w.pid, :shutdown)
    end

    %{s | workers: %{}, guest_health: %{}, binding: nil, deadline: nil, retry: %{}, transport: nil}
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
          source: Map.merge(source, %{transport: acc.transport, boot: boot, epoch: epoch}),
          spec: grant.capture
        }

        start_worker(opts, acc, key)
      else
        acc
      end
    end)
  end

  defp pending_status(s) do
    if(s.binding, do: :pending, else: :closed)
  end

  defp apply_binding(s, binding) do
    if s.binding == binding, do: s, else: stop_all(s)
  end

  defp start_worker(opts, acc, key) do
    case DynamicSupervisor.start_child(H.SourceSupervisor, {H.SourceWorker, opts}) do
      {:ok, pid} ->
        put_in(acc.workers[key], %{pid: pid, ref: Process.monitor(pid), status: :opening})

      _ ->
        put_in(acc.retry[key], now() + 1_000)
    end
  end
end
