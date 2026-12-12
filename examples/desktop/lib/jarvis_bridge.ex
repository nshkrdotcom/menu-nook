defmodule NookDesktop.JarvisBridge do
  @moduledoc """
  Single-owner activity adapter. Native consent is independent of this process.
  The authenticated transport supplies only an epoch and coarse activity state.
  No legacy capture batches, path discovery, or model tool execution enter here.
  """
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias Jarvis.Host.Stream
  @server NookDesktop.Jarvis
  @terminal ~w(completed stale failed uncertain cancelled canceled deleted unavailable skipped)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  def open(bridge), do: call(bridge, {:open, self()})
  def sample(bridge, epoch, activity), do: call(bridge, {:sample, self(), epoch, activity})
  def close(bridge), do: call(bridge, {:close, self()})
  def menu(bridge), do: call(bridge, :menu, 500)
  def status(bridge), do: call(bridge, :status)
  def invoke(bridge, action), do: call(bridge, {:invoke, action})

  defp call(bridge, message, timeout \\ 5_000) do
    GenServer.call(bridge, message, timeout)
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
    {:ok, _} = Jarvis.recall(server, project)

    {:ok,
     %{
       server: server,
       runtime_ref: Process.monitor(runtime),
       project: project,
       routes: routes,
       route: List.first(routes),
       owner: nil,
       owner_ref: nil,
       stream: nil,
       epoch: nil,
       activity: "paused",
       job: nil,
       brief: "none",
       seen_auto: nil,
       auto?: Keyword.get(opts, :auto_brief, false)
     }}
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

        status = %{
          state: next.activity,
          brief: next.brief,
          job: next.job || "",
          commentary: if(result, do: clip(result.text, 512), else: "")
        }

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

    actions =
      Enum.map(state.routes, fn route ->
        %{id: "jarvis.model." <> route["id"], label: "Select " <> route["model"]}
      end)

    actions = actions ++ [%{id: "jarvis.brief", label: "Review current session"}]
    {:reply, %{status: status, actions: actions}, state}
  end

  def handle_call(:status, _, state) do
    state = refresh_job(state)
    {:ok, history} = Jarvis.activity_history(state.server, state.project)
    result = brief_result(state)

    {:reply,
     {:ok,
      %{
        project: state.project,
        state: state.activity,
        model: state.route && state.route["model"],
        brief: state.brief,
        job: state.job,
        result: result,
        history: Enum.take(history, 12)
      }}, state}
  end

  def handle_call({:invoke, "jarvis.model." <> id}, _, state) do
    state = refresh_job(state)
    route = Enum.find(state.routes, &(&1["id"] == id))

    if route && state.brief != "pending",
      do: {:reply, :ok, %{stop_activity(state) | route: route, job: nil, brief: "none"}},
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
    stream =
      if state.stream,
        do: {:ok, state.stream},
        else: Stream.open(state.server, "desktop", state.project)

    sample = if activity == "active", do: :active, else: :idle

    case stream do
      {:ok, binding} ->
        case Stream.sample(binding, sample) do
          {:ok, next} -> {:ok, %{state | stream: next, activity: activity}}
          _ -> {:error, %{state | stream: binding}}
        end

      _ ->
        {:error, state}
    end
  end

  defp stop_activity(%{stream: nil, job: nil} = state),
    do: %{state | activity: "paused", brief: "none", seen_auto: nil}

  defp stop_activity(state) do
    if state.stream, do: Stream.close(state.stream)
    if state.brief == "pending" and state.job, do: Jarvis.cancel(state.server, state.job)
    %{state | stream: nil, activity: "paused", job: nil, brief: "none"}
  end

  defp release(state) do
    if state.owner_ref, do: Process.demonitor(state.owner_ref, [:flush])
    %{stop_activity(state) | owner: nil, owner_ref: nil, epoch: nil}
  end

  defp refresh_job(%{brief: "pending", job: id} = state) do
    case Jarvis.job(state.server, id) do
      {:ok, %{job: %{"status" => status}}} when status in ["completed", "unavailable"] ->
        %{state | brief: "ready"}

      {:ok, %{job: %{"status" => status}}} when status in @terminal ->
        %{state | brief: if(status == "skipped", do: "stale", else: status)}

      {:ok, _} ->
        state

      _ ->
        %{state | brief: "failed"}
    end
  end

  defp refresh_job(state), do: state

  defp brief_result(%{brief: "ready", job: id} = state) do
    case Jarvis.review_card(state.server, state.project) do
      {:ok, %{"job" => %{"id" => ^id}, "deterministic" => facts} = card} ->
        model = card["result"]
        value = model || facts

        text =
          if(model, do: "Model suggestion: ", else: "Deterministic: ") <>
            value["handoff"] <> " Next: " <> value["next_step"]

        clipped = clip(text, 1_000)

        %{
          kind: if(model, do: "commentary", else: "deterministic"),
          text: clipped,
          truncated: byte_size(clipped) < byte_size(text),
          evidence: Enum.map(card["evidence"], & &1["id"]),
          route: state.route
        }

      _ ->
        nil
    end
  end

  defp brief_result(_), do: nil

  defp clip(text, limit), do: text |> String.codepoints() |> Enum.take(limit) |> Enum.join()

  defp maybe_brief(%{auto?: true, activity: activity} = state)
       when activity in ["active", "idle"] do
    case Jarvis.review(state.server, state.project, state.route && state.route["id"], :automatic) do
      {:ok, %{"id" => id}} when id != state.seen_auto ->
        refresh_job(%{state | job: id, brief: "pending", seen_auto: id})

      _ ->
        state
    end
  end

  defp maybe_brief(state), do: state

  defp submit_brief(%{activity: activity} = state) when activity in ["active", "idle"] do
    case Jarvis.review(state.server, state.project, state.route && state.route["id"], :manual) do
      {:ok, %{"id" => id}} -> {:ok, refresh_job(%{state | job: id, brief: "pending"})}
      _ -> {:error, state}
    end
  end

  defp submit_brief(state), do: {:error, state}
end
