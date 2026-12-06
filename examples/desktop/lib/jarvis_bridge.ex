defmodule NookDesktop.JarvisBridge do
  @moduledoc """
  Single-owner activity adapter. Native consent is independent of this process.
  The authenticated transport supplies only an epoch and coarse activity state.
  No legacy capture batches, path discovery, or model tool execution enter here.
  """
  use GenServer
  @compile {:no_warn_undefined, [Jarvis, Jarvis.Host.Stream]}
  alias Jarvis.Host.Stream
  @server NookDesktop.Jarvis
  @brief_interval 60_000
  @terminal ~w(completed stale failed uncertain cancelled canceled deleted)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def open(owner), do: call({:open, owner})
  def sample(owner, epoch, activity), do: call({:sample, owner, epoch, activity})
  def close(owner), do: call({:close, owner})
  def menu, do: call(:menu, 500)
  def status, do: call(:status)
  def invoke(action), do: call({:invoke, action})

  defp call(message, timeout \\ 5_000) do
    GenServer.call(__MODULE__, message, timeout)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:sensitive, true)
    server = Keyword.get(opts, :server, @server)
    project = Keyword.fetch!(opts, :project)
    runtime = GenServer.whereis(server)
    %{routes: routes} = Jarvis.snapshot(server)
    routes = Enum.filter(routes, &(&1["mode"] == "local"))
    {:ok, recall} = Jarvis.recall(server, project)

    {:ok, %{server: server, runtime_ref: Process.monitor(runtime), project: project,
            routes: routes, route: List.first(routes), owner: nil, owner_ref: nil,
            stream: nil, epoch: nil, activity: "paused", job: nil, brief: "none",
            seen_episode: get_in(recall, ["last_episode", "id"]), last_attempt: nil,
            auto?: Keyword.get(opts, :auto_brief, false)}}
  end

  @impl GenServer
  def handle_call({:open, owner}, {owner, _}, %{owner: nil} = state) do
    {:reply, :ok, %{state | owner: owner, owner_ref: Process.monitor(owner)}}
  end

  def handle_call({:open, _}, _, state), do: {:reply, {:error, :stream_busy}, state}

  def handle_call({:sample, owner, epoch, activity}, {owner, _}, %{owner: owner} = state)
      when is_integer(epoch) and epoch in 0..2_147_483_647 and
             activity in ["active", "idle", "paused", "unknown"] do
    state = if state.epoch != epoch, do: stop_activity(state), else: state
    state = %{state | epoch: epoch}

    case observe(state, activity) do
      {:ok, next} ->
        next = next |> refresh_job() |> maybe_brief()
        result = brief_result(next)
        status = %{state: next.activity, brief: next.brief, job: next.job || "",
                   commentary: if(result, do: clip(result.text, 512), else: "")}
        {:reply, {:ok, status}, next}

      {:error, next} ->
        {:reply, {:error, :stream_invalidated}, stop_activity(next)}
    end
  end

  def handle_call({:sample, _, _, _}, _, state), do: {:reply, {:error, :not_owner}, state}

  def handle_call({:close, owner}, {owner, _}, %{owner: owner} = state),
    do: {:reply, :ok, release(state)}

  def handle_call({:close, _}, _, state), do: {:reply, :ok, state}

  def handle_call(:menu, _, state) do
    state = refresh_job(state)
    model = if state.route, do: state.route["model"], else: "no model"
    status = "Jarvis #{state.project}: #{state.activity} | #{model} | #{state.brief}"
    actions = Enum.map(state.routes, fn route ->
      %{id: "jarvis.model." <> route["id"], label: "Select " <> route["model"]}
    end)
    actions = actions ++ [%{id: "jarvis.brief", label: "Brief latest activity interval"}]
    {:reply, %{status: status, actions: actions}, state}
  end

  def handle_call(:status, _, state) do
    state = refresh_job(state)
    {:ok, history} = Jarvis.activity_history(state.server, state.project)
    result = brief_result(state)
    {:reply, {:ok, %{project: state.project, state: state.activity, model: state.route && state.route["model"],
                    brief: state.brief, job: state.job, result: result, history: Enum.take(history, 12)}}, state}
  end

  def handle_call({:invoke, "jarvis.model." <> id}, _, state) do
    state = refresh_job(state)
    route = Enum.find(state.routes, &(&1["id"] == id))
    if route && state.brief != "pending",
      do: {:reply, :ok, %{state | route: route, job: nil, brief: "none"}},
      else: {:reply, {:error, :model_unavailable_or_busy}, state}
  end

  def handle_call({:invoke, "jarvis.brief"}, _, state) do
    state = refresh_job(state)
    case submit_brief(state) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, next} -> {:reply, {:error, :brief_unavailable}, next}
    end
  end

  def handle_call({:invoke, _}, _, state), do: {:reply, {:error, :unknown_action}, state}

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _, _}, %{runtime_ref: ref} = state),
    do: {:stop, :runtime_restarted, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{owner_ref: ref} = state),
    do: {:noreply, release(state)}

  def handle_info(_, state), do: {:noreply, state}

  defp observe(state, activity) when activity in ["paused", "unknown"],
    do: {:ok, %{stop_activity(state) | activity: activity}}

  defp observe(state, activity) do
    stream = if state.stream, do: {:ok, state.stream}, else: Stream.open(state.server, "desktop", state.project)
    sample = if activity == "active", do: :active, else: :idle
    case stream do
      {:ok, binding} ->
        case Stream.sample(binding, sample) do
          {:ok, next} -> {:ok, %{state | stream: next, activity: activity}}
          _ -> {:error, %{state | stream: binding}}
        end
      _ -> {:error, state}
    end
  end

  defp stop_activity(%{stream: nil, job: nil} = state), do: %{state | activity: "paused", brief: "none"}

  defp stop_activity(state) do
    if state.stream, do: Stream.close(state.stream)
    if state.brief == "pending" and state.job, do: Jarvis.cancel(state.server, state.job)
    # Mark existing episodes as seen after a break; never auto-brief a prior
    # interrupted or historical interval on a new consent epoch.
    seen = case Jarvis.recall(state.server, state.project) do
      {:ok, recall} -> get_in(recall, ["last_episode", "id"])
      _ -> state.seen_episode
    end
    %{state | stream: nil, activity: "paused", job: nil, brief: "none", seen_episode: seen}
  end

  defp release(state) do
    if state.owner_ref, do: Process.demonitor(state.owner_ref, [:flush])
    %{stop_activity(state) | owner: nil, owner_ref: nil, epoch: nil}
  end

  defp refresh_job(%{brief: "pending", job: id} = state) do
    case Jarvis.job(state.server, id) do
      {:ok, %{job: %{"status" => "completed"}, result: %{result: %{kind: :commentary}}}} ->
        %{state | brief: "ready"}
      {:ok, %{job: %{"status" => status}}} when status in @terminal ->
        %{state | brief: if(status == "completed", do: "failed", else: status)}
      {:ok, _} -> state
      _ -> %{state | brief: "failed"}
    end
  end

  defp refresh_job(state), do: state

  defp brief_result(%{brief: "ready"} = state) do
    case Jarvis.job(state.server, state.job) do
      {:ok, %{result: %{result: %{kind: :commentary, text: text}, evidence_refs: refs, route: route}}} ->
        clipped = clip(text, 1_000)
        %{kind: "commentary", text: clipped, truncated: byte_size(clipped) < byte_size(text),
          evidence: refs, route: route}
      _ -> nil
    end
  end

  defp brief_result(_), do: nil

  defp clip(text, limit), do: text |> String.codepoints() |> Enum.take(limit) |> Enum.join()

  defp maybe_brief(%{auto?: true, activity: "idle", brief: status} = state) when status != "pending" do
    case Jarvis.recall(state.server, state.project) do
      {:ok, %{"last_episode" => %{"id" => id, "reason" => "session_inactive"}}} when id != state.seen_episode ->
        state = %{state | seen_episode: id}
        if due?(state), do: elem(submit_brief(state), 1), else: state
      _ -> state
    end
  end

  defp maybe_brief(state), do: state
  defp due?(%{last_attempt: nil}), do: true
  defp due?(state), do: System.monotonic_time(:millisecond) - state.last_attempt >= @brief_interval

  defp submit_brief(%{activity: activity, route: route, brief: status} = state)
       when activity in ["active", "idle"] and not is_nil(route) and status != "pending" do
    if due?(state) do
      id = "brief-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      state = %{state | last_attempt: System.monotonic_time(:millisecond)}
      case Stream.brief(state.server, state.project, route["id"], id) do
        {:ok, %{status: :accepted}} -> {:ok, %{state | job: id, brief: "pending"}}
        _ -> {:error, %{state | job: nil, brief: "failed"}}
      end
    else
      {:error, state}
    end
  end

  defp submit_brief(state), do: {:error, state}
end
