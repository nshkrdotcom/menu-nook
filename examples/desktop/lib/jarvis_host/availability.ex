defmodule NookDesktop.JarvisHost.Availability do
  @moduledoc "Isolate private recovery and restart pressure from the public provider."
  use GenServer
  alias NookDesktop.JarvisHost, as: H

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def status do
    GenServer.call(__MODULE__, :status, 100)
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
        timer = Process.send_after(self(), {:healthy, pid}, 60_000)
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

  def handle_info(:restart, %{child: nil} = s),
    do: {:noreply, %{s | timer: nil, status: :starting}, {:continue, :start}}

  def handle_info(_, s), do: {:noreply, s}

  defp retry(s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    timer = Process.send_after(self(), :restart, s.delay)

    {:noreply,
     %{s | status: :recovery_required, child: nil, timer: timer, delay: min(s.delay * 2, 30_000)}}
  end

  @impl true
  def terminate(_, s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    if s.child && Process.alive?(s.child), do: Supervisor.stop(s.child, :shutdown, 4_000)
    :ok
  catch
    :exit, _ -> :ok
  end
end
