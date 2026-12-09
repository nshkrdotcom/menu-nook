defmodule NookDesktop.JarvisHost.Checkout do
  @moduledoc "Independent, authorized checkout observation. No desktop or browser dependency."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}
  @server NookDesktop.Jarvis
  @source "checkout"
  @heartbeat 1_000
  @worker_timeout 150_000

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def status, do: GenServer.call(__MODULE__, :status)
  def grant(id, allowed), do: GenServer.call(__MODULE__, {:grant, id, allowed}, 10_000)
  def preferences(prefs), do: GenServer.call(__MODULE__, {:preferences, prefs}, 10_000)
  def pause, do: GenServer.call(__MODULE__, {:pause, true}, 10_000)
  def resume, do: GenServer.call(__MODULE__, {:pause, false}, 10_000)

  @impl true
  def init(_config) do
    Process.flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :poll, 0)
    {:ok, %{generation: nil, seq: 0, projects: [], route: nil, paused: false,
      configured: false, worker: nil, cursor: %{}, next: nil, index: 0, results: %{}}}
  end

  @impl true
  def handle_call(:status, _, s) do
    {:reply, Map.take(s, [:projects, :route, :paused, :results]), s}
  end
  def handle_call({:grant, project, allowed}, _, s) when is_boolean(allowed) do
    # Persist denial first, so a crash cannot restore an obsolete grant. The
    # runtime generation fence completes before the successful reply.
    case H.Registry.checkout_grant(project, allowed) do
      :ok ->
        next = s |> disconnect() |> sync()
        {:reply, if(next.configured, do: :ok, else: {:error, :authority_sync_failed}), next}
      error -> {:reply, error, s}
    end
  end
  def handle_call({:preferences, prefs}, _, s) do
    # A route change invalidates all in-flight results before acknowledging
    # the preference. A pin change alone never controls checkout authority.
    result = H.Registry.preferences(prefs)
    next = if result == :ok, do: sync(s), else: s
    {:reply, if(result == :ok and not next.configured, do: {:error, :authority_sync_failed}, else: result), next}
  end
  def handle_call({:pause, paused}, _, s) do
    case H.Registry.checkout_pause(paused) do
      :ok ->
        resume_result = if paused, do: :ok, else: Jarvis.resume(@server)
        next = s |> disconnect() |> sync()
        result = if resume_result == :ok and next.configured and next.paused == paused,
          do: :ok, else: {:error, :pause_sync_failed}
        {:reply, result, next}
      error ->
        # Still stop locally if durable pause failed. Do not claim persistence.
        next = if paused, do: disconnect(s), else: s
        if paused, do: Jarvis.pause(@server)
        {:reply, error, next}
    end
  end

  @impl true
  def handle_info(:poll, s) do
    s = s |> sync() |> heartbeat() |> maybe_launch()
    Process.send_after(self(), :poll, @heartbeat)
    {:noreply, s}
  end
  def handle_info({:checkout_result, token, history, work}, %{worker: %{token: token} = worker} = s) do
    Process.demonitor(worker.monitor, [:flush])
    s = %{s | worker: nil}
    # Recheck persistent authority before admission. A changed authority also
    # invalidates the runtime generation, which is checked on every batch.
    s = sync(s)
    if worker.generation == s.generation and worker.project in s.projects and not s.paused do
      {:noreply, settle(s, worker, history, work)}
    else
      {:noreply, s}
    end
  end
  def handle_info({:DOWN, monitor, :process, _, _}, %{worker: %{monitor: monitor} = worker} = s) do
    {:noreply, put_result(%{s | worker: nil}, worker.project, :worker_failed)}
  end
  def handle_info(_, s), do: {:noreply, s}

  defp sync(s) do
    policy = H.Registry.checkout_policy()
    prefs = H.Registry.preferences()
    runtime = Jarvis.snapshot(@server)
    paused = policy.paused or runtime.mode == :paused
    projects = if paused, do: [], else: policy.projects
    route = H.World.background_route(runtime.routes, prefs.model, projects != [], true)
    s = if projects != s.projects or paused != s.paused, do: disconnect(s), else: s

    # This process is the only background route owner in the independent host.
    # Even an unavailable model must not stop deterministic acquisition.
    with :ok <- Jarvis.configure_checkout(@server, projects),
         :ok <- Jarvis.configure_background(@server, route),
         :ok <- apply_pause(policy.paused, runtime.mode) do
      %{s | projects: projects, paused: paused, route: route, configured: true}
    else
      _ -> %{disconnect(s) | configured: false, projects: [], route: nil}
    end
  end

  defp apply_pause(true, :running), do: Jarvis.pause(@server)
  defp apply_pause(_, _), do: :ok

  defp heartbeat(%{configured: true, paused: false, projects: [_ | _]} = s) do
    s = if s.generation do
      s
    else
      case Jarvis.connect_source(@server, @source) do
        {:ok, generation} -> %{s | generation: generation, seq: 0}
        _ -> s
      end
    end
    if s.generation do
      case send_batch(s, [{:heartbeat, %{}}]) do
        {:ok, next} -> next
        {:error, _} -> disconnect(s)
      end
    else
      s
    end
  end
  defp heartbeat(s), do: s

  defp maybe_launch(%{worker: worker} = s) when not is_nil(worker) do
    if System.monotonic_time(:millisecond) >= worker.deadline do
      put_result(cancel(s), worker.project, :acquisition_timeout)
    else
      s
    end
  end
  defp maybe_launch(%{configured: true, paused: false, generation: generation, projects: [_ | _]} = s)
       when not is_nil(generation) do
    now = System.monotonic_time(:millisecond)
    if is_nil(s.next) or s.next <= now do
      project = Enum.at(s.projects, rem(s.index, length(s.projects)))
      case Jarvis.checkout_position(@server, project) do
        {:ok, %{"frontier" => previous, "progress" => progress}} ->
          owner = self()
          token = make_ref()
          cursor = s.cursor[project]
          {pid, monitor} = :erlang.spawn_opt(fn ->
            Process.flag(:sensitive, true)
            history = H.Work.acquire_history(project, previous, H.Registry, progress)
            work = H.Work.acquire_project(H.Work.project_grant(project), H.Registry, cursor, :checkout)
            send(owner, {:checkout_result, token, history, work})
          end, [:link, :monitor])
          worker = %{token: token, pid: pid, monitor: monitor, project: project,
            generation: generation, previous: previous, deadline: now + @worker_timeout}
          %{s | worker: worker, next: now + H.Work.interval_ms(), index: s.index + 1}
        _ -> put_result(%{s | next: now + H.Work.interval_ms()}, project, :frontier_unavailable)
      end
    else
      s
    end
  end
  defp maybe_launch(s), do: s

  defp settle(s, worker, history, work) do
    project = worker.project
    {s, history_status} = case history do
      {:ok, nil, 0} -> {s, :current}
      {:ok, sample, remaining} ->
        data = %{project_id: project, sample: sample, previous: worker.previous}
        case send_batch(s, [{:checkout_commit, data}]) do
          {:ok, next} -> {next, {:committed, remaining, sample["coverage"]}}
          {:error, reason} -> {s, {:admission_failed, reason}}
        end
      {:error, reason} -> {s, {:history_unavailable, reason}}
    end
    {s, work_status} = case work do
      {:ok, samples, cursor, status, facts, _active} ->
        entries = [{:project_status, %{project_id: project, facts: facts}} | Enum.map(samples, fn sample ->
          {:work_sample, %{project_id: project, sample: sample}}
        end)]
        case send_batch(s, entries) do
          {:ok, next} -> {%{next | cursor: Map.put(next.cursor, project, cursor)}, status}
          {:error, reason} -> {s, {:admission_failed, reason}}
        end
      {:error, reason} -> {s, {:working_tree_unavailable, reason}}
    end
    put_result(s, project, %{history: history_status, working: work_status})
  end

  defp send_batch(s, entries) do
    batch = Enum.with_index(entries, s.seq + 1) |> Enum.map(fn {{kind, data}, sequence} ->
      struct!(Jarvis.Observation, source_id: @source, generation: s.generation,
        sequence: sequence, kind: kind, data: data)
    end)
    case Jarvis.ingest_batch(@server, batch) do
      :ok -> {:ok, %{s | seq: s.seq + length(batch)}}
      error -> error
    end
  end

  defp put_result(s, project, result), do: %{s | results: Map.put(s.results, project, result)}

  defp cancel(%{worker: nil} = s), do: s
  defp cancel(s) do
    Process.demonitor(s.worker.monitor, [:flush])
    Process.exit(s.worker.pid, :kill)
    %{s | worker: nil}
  end

  defp disconnect(s) do
    s = cancel(s)
    if s.generation, do: Jarvis.disconnect_source(@server, @source, s.generation)
    %{s | generation: nil, seq: 0, next: nil, cursor: %{}, results: %{}}
  end

  @impl true
  def terminate(_, s) do
    cancel(s)
    :ok
  end
end
