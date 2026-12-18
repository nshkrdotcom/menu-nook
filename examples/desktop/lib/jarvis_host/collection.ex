defmodule NookDesktop.JarvisHost.Collection do
  @moduledoc "Owner-controlled collection lifecycle. Gate and worker authority follow monitored OTP processes."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def status, do: GenServer.call(__MODULE__, :status, 10_000)
  def pause, do: GenServer.call(__MODULE__, :pause, 45_000)
  def resume, do: GenServer.call(__MODULE__, :resume, 45_000)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    send(self(), :bind)
    {:ok, %{config: config, gate: nil, boot: H.id(), epoch: 1,
      paused: H.CollectionControl.paused?(config), active: false}}
  end

  @impl true
  def handle_call(:status, _, s) do
    health = if s.gate, do: Jarvis.gate_health(s.gate), else: %{phase: :closed,
      persistence_pending: false, storage_busy: false, usage: nil, waiting: 0}
    {:reply, Map.merge(health, %{host_paused: s.paused, transport_paused: not s.active,
      live: s.active, sources: H.SourceManager.status(),
      interpret: not is_nil(s.config[:context_route]), memory: not is_nil(s.config[:memory])}), s}
  end

  def handle_call(:pause, _, s) do
    s = %{s | paused: true, active: false, epoch: s.epoch + 1}
    result = if s.gate, do: Jarvis.collection_state(s.gate, :stop), else: :ok
    H.SourceManager.deactivate()
    H.Session.observe(nil, s.gate)
    guest = H.CollectionControl.pause(s.config)
    send(self(), :transition)
    {:reply, if(guest == :ok, do: result, else: {:error, :guest_pause_failed}), s}
  end

  def handle_call(:resume, _, %{paused: true} = s) do
    case H.CollectionControl.resume(s.config) do
      :ok ->
        send(self(), :transition)
        {:reply, :ok, %{s | paused: false, epoch: s.epoch + 1}}
      error -> {:reply, error, s}
    end
  end
  def handle_call(:resume, _, s), do: {:reply, :ok, s}

  @impl true
  def handle_info(:bind, s) do
    case H.ProfileOwner.bind() do
      {:ok, gate} ->
        Process.monitor(gate)
        send(self(), :transition)
        {:noreply, %{s | gate: gate}}
      _ ->
        Process.send_after(self(), :bind, 250)
        {:noreply, s}
    end
  end
  def handle_info(:transition, %{gate: nil} = s), do: {:noreply, s}
  def handle_info(:transition, %{paused: true} = s) do
    case Jarvis.collection_state(s.gate, {:disarmed, s.boot, s.epoch}) do
      :ok ->
        :ok = H.Session.observe(frame(s, :disarmed), s.gate)
        {:noreply, s}
      _ -> retry(s)
    end
  end
  def handle_info(:transition, %{active: true} = s), do: {:noreply, s}
  def handle_info(:transition, s) do
    with :confirm_arm <- Jarvis.collection_state(s.gate, {:arming, s.boot, s.epoch}),
         :ok <- Jarvis.collection_state(s.gate, {:confirmed, s.boot, s.epoch}) do
      H.SourceManager.activate(s.gate, s.boot, s.epoch)
      :ok = H.Session.observe(frame(s, :armed), s.gate)
      {:noreply, %{s | active: true}}
    else
      _ -> retry(%{s | epoch: s.epoch + 1})
    end
  end
  def handle_info({:DOWN, _, :process, gate, _}, %{gate: gate} = s), do: {:stop, :gate_lost, s}
  def handle_info(_, s), do: {:noreply, s}

  defp frame(s, state), do: %{boot: s.boot, epoch: s.epoch, state: state}
  defp retry(s) do
    Process.send_after(self(), :transition, 500)
    {:noreply, s}
  end
end
