defmodule NookDesktop.JarvisHost.Collection do
  @moduledoc "Owner intent, monitored admission authority and actual source lifecycle."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def status, do: GenServer.call(__MODULE__, :status, 10_000)
  def pause, do: GenServer.call(__MODULE__, :pause, 90_000)
  def resume, do: GenServer.call(__MODULE__, :resume, 150_000)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    send(self(), :bind)
    {:ok, %{config: config, gate: nil, boot: H.id(), epoch: 1,
      intent: H.CollectionControl.intent(config), guest: :unknown, recovery: false}}
  end

  @impl true
  def handle_call(:status, _, s) do
    health = health(s)
    sources = H.SourceManager.status()
    paused = s.intent != :running
    armed = health.phase == :armed
    ready = is_pid(s.gate) and paused and s.intent == :paused and s.guest == :stopped and drained?(health) and
      Enum.all?(sources, fn {_, status} -> status == :closed end)
    {:reply, Map.merge(health, %{host_paused: paused, transport_paused: not armed,
      live: armed, sources: sources, pause_intent: s.intent, guest_state: s.guest,
      maintenance_ready: ready, recovery_required: s.recovery,
      coverage: :best_effort, interpret: not is_nil(s.config[:context_route]), memory: not is_nil(s.config[:memory])}), s}
  end

  def handle_call(:pause, _, s) do
    # Persist intent first (crash-safe inhibition), but fence regardless of
    # publication outcome. Existing issued transactions settle under Gate.
    intent = H.CollectionControl.persist_pause(s.config)
    fenced = fence(s)
    guest = H.CollectionControl.stop_producers(s.config)
    next = %{s | intent: if(intent == :ok, do: :paused, else: :invalid),
      guest: if(guest == :ok, do: :stopped, else: :unknown), epoch: s.epoch + 1,
      recovery: intent != :ok or fenced != :ok or guest != :ok}
    next = publish_stopped(next)
    result = cond do
      intent != :ok -> {:error, :pause_intent_failed}
      fenced != :ok -> {:error, :admission_unavailable}
      guest != :ok -> {:error, :guest_pause_failed}
      not drained?(health(next)) -> {:error, :persistence_pending}
      true -> :ok
    end
    {:reply, result, next}
  end

  def handle_call(:resume, _, %{intent: :paused} = s) do
    # ProfileOwner serializes this with maintenance. Never restart producers
    # while a maintenance task owns the exclusive stopped profile.
    case H.ProfileOwner.resume_collection() do
      :ok ->
        guest = if H.CollectionControl.configured?(s.config), do: :active, else: :not_configured
        next = %{s | intent: :running, guest: guest, recovery: false, epoch: s.epoch + 1}
        next = arm(next)
        {:reply, if(next.recovery, do: {:error, :admission_unavailable}, else: :ok), next}
      {:error, :maintenance_unavailable} = error ->
        {:reply, error, s}
      error ->
        {:reply, error, %{s | guest: :unknown, intent: H.CollectionControl.intent(s.config), recovery: true}}
    end
  end
  def handle_call(:resume, _, s), do: {:reply, {:error, :pause_required}, s}

  @impl true
  def handle_info(:bind, s) do
    case H.ProfileOwner.bind() do
      {:ok, gate} ->
        Process.monitor(gate)
        next = %{s | gate: gate}
        if next.intent == :running do
          guest = case H.CollectionControl.observed(s.config) do
            :ok -> :active
            :not_configured -> :not_configured
            _ -> :unknown
          end
          {:noreply, arm(%{next | guest: guest})}
        else
          # Crash between persisted intent and external shutdown is settled
          # before maintenance is advertised again.
          guest = H.CollectionControl.stop_producers(s.config)
          {:noreply, publish_stopped(%{next | guest: if(guest == :ok, do: :stopped, else: :unknown)})}
        end
      _ ->
        Process.send_after(self(), :bind, 250)
        {:noreply, s}
    end
  end

  def handle_info({:jarvis_authority_closed, gate}, %{gate: gate} = s) do
    if s.intent == :running and health(s).phase == :closed do
      H.SourceManager.deactivate()
      H.Session.observe(nil, gate)
      {:noreply, publish_stopped(%{s | recovery: s.recovery or s.intent == :running})}
    else
      {:noreply, s}
    end
  end

  def handle_info({:jarvis_authority_drained, gate}, %{gate: gate} = s),
    do: {:noreply, if(health(s).phase == :closed, do: publish_stopped(s), else: s)}

  def handle_info({:DOWN, _, :process, gate, _}, %{gate: gate} = s), do: {:stop, :gate_lost, s}
  def handle_info(_, s), do: {:noreply, s}

  defp fence(s) do
    result = if s.gate, do: Jarvis.collection_state(s.gate, :stop)
    :ok = H.SourceManager.deactivate()
    :ok = H.Session.observe(nil, s.gate)

    if result in [:ok, {:error, :persistence_pending}] and health(s).phase == :closed,
      do: :ok,
      else: {:error, :admission_unavailable}
  end

  defp arm(s) do
    with :confirm_arm <- Jarvis.collection_state(s.gate, {:arming, s.boot, s.epoch}),
         :ok <- Jarvis.collection_state(s.gate, {:confirmed, s.boot, s.epoch}),
         :ok <- H.SourceManager.activate(s.gate),
         :ok <- H.Session.observe(frame(s, :armed), s.gate) do
      s
    else
      _ ->
        fence(s)
        publish_stopped(%{s | recovery: true})
    end
  end

  defp publish_stopped(s) do
    if s.gate && drained?(health(s)) do
      case Jarvis.collection_state(s.gate, {:disarmed, s.boot, s.epoch}) do
        :ok -> H.Session.observe(frame(s, :disarmed), s.gate)
        _ -> :ok
      end
    end
    s
  end

  defp health(%{gate: nil}), do: %{phase: :closed, persistence_pending: false, storage_busy: false, maintenance: false, usage: nil, waiting: 0}
  defp health(%{gate: gate}), do: Jarvis.gate_health(gate)
  defp drained?(h), do: h.phase == :closed and not h.persistence_pending and not h.storage_busy and not h.maintenance
  defp frame(s, state), do: %{boot: s.boot, epoch: s.epoch, state: state}
end
