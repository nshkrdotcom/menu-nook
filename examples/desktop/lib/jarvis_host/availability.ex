defmodule NookDesktop.JarvisHost.Availability do
  @moduledoc "Isolate private recovery and restart pressure from the public provider."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def status(server \\ __MODULE__) do
    GenServer.call(server, :status, 100)
  catch
    :exit, _ -> :unavailable
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:sensitive, true)

    {:ok,
     %{
       child: nil,
       status: :starting,
       timer: nil,
       schedule: Keyword.get(opts, :schedule, &Process.send_after/3),
       delay: 1_000,
       start: Keyword.get(opts, :start, &start_private/0)
     }, {:continue, :start}}
  end

  defp start_private do
    with {:ok, config} <- H.configuration(), do: H.Supervisor.start_link(config)
  end

  @impl true
  def handle_continue(:start, s) do
    case s.start.() do
      {:ok, pid} when is_pid(pid) ->
        timer = s.schedule.(self(), {:healthy, pid}, 60_000)
        {:noreply, %{s | child: pid, status: :running, timer: timer}}

      :setup_required ->
        {:noreply, %{s | status: :setup_required}}

      _ ->
        retry(s)
    end
  rescue
    _ -> retry(s)
  catch
    :exit, _ -> retry(s)
  end

  @impl true
  def handle_call(:status, _, s), do: {:reply, s.status, s}

  @impl true
  def handle_info({:EXIT, pid, _}, %{child: pid} = s) when is_pid(pid), do: retry(s)

  def handle_info({:healthy, pid}, %{child: pid} = s),
    do: {:noreply, %{s | delay: 1_000, timer: nil}}

  def handle_info({:restart, token}, %{child: nil, timer: {token, _}} = s),
    do: {:noreply, %{s | timer: nil, status: :starting}, {:continue, :start}}

  def handle_info(_, s), do: {:noreply, s}

  defp cancel_timer(nil), do: :ok
  defp cancel_timer({_, ref}), do: Process.cancel_timer(ref)
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp retry(s) do
    cancel_timer(s.timer)
    token = make_ref()
    timer = {token, s.schedule.(self(), {:restart, token}, s.delay)}

    {:noreply,
     %{s | status: :recovery_required, child: nil, timer: timer, delay: min(s.delay * 2, 30_000)}}
  end

  @impl true
  def terminate(_, s) do
    cancel_timer(s.timer)
    if s.child && Process.alive?(s.child), do: Supervisor.stop(s.child, :shutdown, 4_000)
    :ok
  catch
    :exit, _ -> :ok
  end
end
