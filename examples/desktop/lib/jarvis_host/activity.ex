defmodule NookDesktop.JarvisHost.Activity do
  @moduledoc "Single native poll, consent epoch and session-review orchestration. No model or Git work in this process."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def status, do: GenServer.call(__MODULE__, :status, 10_000)
  def pause, do: GenServer.call(__MODULE__, :pause, 10_000)
  def resume, do: GenServer.call(__MODULE__, :resume, 10_000)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    key = H.id() <> H.id()

    if config.helper do
      :ok = H.Session.invalidate_previews()
      :ok = File.write(Path.join(config.dir, "wire.key"), key)
    end

    Process.send_after(self(), :poll, 0)

    {:ok,
     %{
       config: config,
       key: key,
       session: H.id(),
       wire_seq: 0,
       gate: nil,
       frame: nil,
       host_paused: H.GuestFiles.paused?(config),
       transport_paused: not is_nil(config.helper),
       live: false
     }}
  end

  @impl true
  def handle_call(:status, _, s) do
    health =
      if s.gate,
        do: Jarvis.gate_health(s.gate),
        else: %{
          phase: :closed,
          persistence_pending: false,
          storage_busy: false,
          usage: nil,
          waiting: 0
        }

    {:reply,
     %{
       phase: health.phase,
       persistence_pending: health.persistence_pending,
       storage_busy: health.storage_busy,
       usage: health.usage,
       waiting: health.waiting,
       transport_paused: s.transport_paused,
       host_paused: s.host_paused,
       live: s.live,
       sources: H.SourceManager.status(),
       guest_health: H.SourceManager.guest_health()
     }, s}
  end

  def handle_call(:pause, _, s) do
    guest = H.GuestFiles.pause(s.config)
    s = stop_control(s)
    H.Session.invalidate_previews()

    result =
      cond do
        guest != :ok -> {:error, :guest_pause_failed}
        persistence_pending?(s) -> {:error, :persistence_pending}
        true -> :ok
      end

    {:reply, result, %{s | host_paused: true, transport_paused: true}}
  end

  def handle_call(:resume, _, s) do
    case H.GuestFiles.resume(s.config) do
      :ok -> {:reply, :ok, %{s | host_paused: false}}
      error -> {:reply, error, s}
    end
  end

  def handle_call(_, _, s),
    do: {:reply, {:error, :unsupported_command}, s}

  @impl true
  def handle_info(:poll, %{gate: nil} = s) do
    case H.ProfileOwner.bind() do
      {:ok, gate} ->
        handle_info(:poll, %{s | gate: gate})

      :retry ->
        Process.send_after(self(), :poll, 50)
        {:noreply, s}
    end
  end

  def handle_info(:poll, s) do
    started = now()

    next = if s.config.helper || Map.has_key?(s.config, :exchange), do: poll(s), else: s
    Process.send_after(self(), :poll, max(0, 250 - (now() - started)))
    {:noreply, next}
  end

  def handle_info(_, s), do: {:noreply, s}
  defp now, do: System.monotonic_time(:millisecond)

  defp exchange(%{config: %{exchange: run}} = s, request), do: run.(s.key, request)

  defp exchange(s, request),
    do:
      H.Process.run(s.config.helper, ["--jarvis-exchange", s.config.dir],
        input: request,
        timeout: 900
      )

  defp poll(s) do
    verb =
      cond do
        is_nil(s.frame) -> :hello
        s.host_paused -> :disarm
        s.frame.state == :arming -> :confirm_arm
        true -> :poll
      end

    control(s, verb)
  end

  defp control(s, verb) do
    challenge = H.id()
    seq = s.wire_seq + 1
    boot = s.frame && s.frame.boot
    epoch = if verb in [:disarm, :confirm_arm], do: s.frame.epoch, else: 0
    request = H.Wire.request(s.key, s.session, seq, boot, challenge, verb, epoch)
    s = %{s | wire_seq: seq}
    started = now()

    with {:ok, raw} <- exchange(s, request),
         {:ok, frame} <- H.Wire.response(s.key, s.session, seq, boot, challenge, raw),
         true <- now() - started < 1_000 and fresh?(s.frame, frame),
         true <- expected_reply?(verb, frame, epoch),
         true <-
           arm_permitted?(frame, s),
         state = if(verb == :confirm_arm, do: :confirmed, else: frame.state),
         result <- Jarvis.native_state(s.gate, {state, frame.boot, frame.epoch}),
         true <-
           result in [:ok, :confirm_arm] or
             (result == {:error, :persistence_pending} and
                state in [:disarmed, :locked, :stopping]) do
      H.DesktopTrace.observe(frame)

      H.SourceManager.observe(frame, s.gate, %{
        key: s.key,
        session: s.session,
        helper: s.config.helper,
        dir: s.config.dir,
        exchange: Map.get(s.config, :exchange)
      })

      :ok = H.Session.observe(frame, s.gate)
      %{s | frame: frame, live: true, transport_paused: frame.state != :armed}
    else
      _ -> lost(s)
    end
  end

  defp expected_reply?(:confirm_arm, frame, epoch),
    do: frame.state == :armed and frame.epoch == epoch

  defp expected_reply?(:disarm, frame, _), do: frame.state in [:disarmed, :locked, :stopping]
  defp expected_reply?(verb, _, _), do: verb in [:hello, :poll]

  def fresh?(nil, _), do: true

  def fresh?(%{boot: boot, epoch: old} = a, %{boot: boot, epoch: new} = b),
    do:
      new > old or
        (new == old and
           (a.state == b.state or
              {a.state, b.state} in [
                {:arming, :armed},
                {:locked, :disarmed},
                {:disarmed, :locked}
              ]))

  def fresh?(_, _), do: false

  defp stop_control(%{gate: nil} = s), do: s

  defp stop_control(s) do
    Jarvis.native_state(s.gate, :stop)
    H.SourceManager.observe(nil, s.gate)
    H.Session.observe(nil, s.gate)
    if s.frame, do: control(%{s | host_paused: true}, :disarm), else: s
  end

  defp lost(s) do
    H.DesktopTrace.disconnected()
    Jarvis.native_state(s.gate, :stop)
    H.SourceManager.observe(nil, s.gate)
    H.Session.observe(nil, s.gate)
    %{s | frame: nil, live: false, transport_paused: true}
  end

  defp persistence_pending?(%{gate: nil}), do: false
  defp persistence_pending?(s), do: Jarvis.gate_health(s.gate).persistence_pending

  defp arm_permitted?(frame, s), do: frame.state != :arming or not s.host_paused
end
