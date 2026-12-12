defmodule NookDesktop.JarvisHost.Activity do
  @moduledoc "Single native poll, consent epoch and session-review orchestration. No model or Git work in this process."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def pin(id), do: GenServer.call(__MODULE__, {:pin, id}, 10_000)
  def model(name), do: GenServer.call(__MODULE__, {:model, name}, 10_000)
  def automatic(value), do: GenServer.call(__MODULE__, {:automatic, value}, 10_000)

  def work_permission(project, allowed),
    do: GenServer.call(__MODULE__, {:work_permission, project, allowed}, 10_000)

  def note(project, text), do: GenServer.call(__MODULE__, {:note, project, text}, 10_000)
  def review(project, note), do: GenServer.call(__MODULE__, {:review, project, note}, 10_000)
  def world(project), do: GenServer.call(__MODULE__, {:world, project}, 10_000)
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

    current = Map.get(config, :journal_format) == 1

    prefs =
      if current,
        do: %{pin: nil, model: config.model, auto_review: false},
        else: H.Registry.preferences()

    routes =
      if current,
        do:
          if(config.context_route,
            do: [Jarvis.Cognition.Route.public(config.context_route)],
            else: []
          ),
        else: Jarvis.snapshot(@server).routes |> Enum.filter(&(&1["mode"] == "local"))

    Process.send_after(self(), :poll, 0)

    {:ok,
     %{
       config: config,
       key: key,
       session: H.id(),
       wire_seq: 0,
       gate: nil,
       frame: nil,
       pin: prefs.pin,
       model: prefs.model,
       auto_review: prefs.auto_review,
       routes: routes,
       note: nil,
       last_review: nil,
       card_revision: nil,
       native_card_live: false,
       last_card: nil,
       host_paused: if(current, do: false, else: H.Registry.checkout_policy().paused),
       transport_paused: not is_nil(config.helper),
       live: false,
       background_route: nil,
       background_error: nil,
       work_status: :independent_checkout
     }}
  end

  @impl true
  def handle_call(:status, _, %{config: %{journal_format: 1}} = s) do
    health = if s.gate, do: Jarvis.gate_health(s.gate), else: %{phase: :closed}

    {:reply,
     %{
       phase: health.phase,
       persistence_pending: persistence_pending?(s),
       transport_paused: s.transport_paused,
       host_paused: s.host_paused,
       live: s.live,
       sources: H.SourceManager.status()
     }, s}
  end

  def handle_call(:pause, _, %{config: %{journal_format: 1}} = s) do
    s = stop_control(s)
    H.Session.invalidate_previews()

    {:reply, if(persistence_pending?(s), do: {:error, :persistence_pending}, else: :ok),
     %{s | host_paused: true, transport_paused: true}}
  end

  def handle_call(:resume, _, %{config: %{journal_format: 1}} = s),
    do: {:reply, :ok, %{s | host_paused: false}}

  def handle_call(_, _, %{config: %{journal_format: 1}} = s),
    do: {:reply, {:error, :unsupported_command}, s}

  def handle_call(:status, _, s) do
    status =
      Map.take(s, [
        :pin,
        :model,
        :routes,
        :auto_review,
        :live,
        :host_paused,
        :transport_paused,
        :native_card_live,
        :background_route,
        :background_error,
        :work_status
      ])

    checkout = H.Checkout.status()

    status =
      Map.merge(status, %{
        persistence_pending: persistence_pending?(s),
        background_route: checkout.route,
        host_paused: checkout.paused,
        work_status: checkout.results,
        work_grant: nil,
        work_permission: H.Registry.work_permission(s.pin),
        foreground_application:
          if(armed?(s), do: s.frame && Map.get(s.frame, :application), else: nil)
      })

    {:reply, status, s}
  end

  def handle_call({:world, project}, _, s) do
    {:reply, world(s, project), s}
  end

  def handle_call({:pin, id}, _, s) do
    if is_nil(id) or id in H.Registry.ids() do
      change_preferences(s, %{pin: id}, id != s.pin)
    else
      {:reply, {:error, :unknown_project}, s}
    end
  end

  def handle_call({:model, model}, _, s) do
    if is_nil(model) or Enum.any?(s.routes, &(&1["model"] == model)) do
      change_preferences(s, %{model: model}, model != s.model)
    else
      {:reply, {:error, :unknown_local_model}, s}
    end
  end

  def handle_call({:automatic, auto}, _, s) when is_boolean(auto),
    do: change_preferences(s, %{auto_review: auto}, auto != s.auto_review)

  def handle_call({:work_permission, project, allowed}, _, s) when is_boolean(allowed) do
    case H.Registry.work_permission(project, allowed) do
      :ok ->
        # A serialized permission change invalidates the old binding before a
        # subsequent poll can confirm an in-flight result.
        next =
          if s.pin == project do
            H.Session.invalidate_previews()
            disconnect(s)
          else
            s
          end

        {:reply, :ok, next}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call({:note, project, text}, _, s) do
    if armed?(s) and s.pin == project and is_binary(text) and String.valid?(text) and
         byte_size(text) <= 1024 and not String.contains?(text, <<0>>) do
      {:reply, :ok, %{s | note: if(String.trim(text) == "", do: nil, else: text)}}
    else
      {:reply, {:error, :note_requires_armed_pin}, s}
    end
  end

  def handle_call({:review, project, note}, _, s) do
    if armed?(s) and project == s.pin do
      result = Jarvis.review(@server, project, route(s), :manual, note)
      {:reply, result, s}
    else
      {:reply, {:error, :review_requires_armed_pin}, s}
    end
  end

  def handle_call(:pause, _, s) do
    s = stop_control(s)
    result = H.Checkout.pause()
    H.Session.invalidate_previews()

    result =
      if result == :ok and persistence_pending?(s),
        do: {:error, :persistence_pending},
        else: result

    {:reply, result, %{disconnect(s) | host_paused: true, transport_paused: true}}
  end

  def handle_call(:resume, _, s) do
    result = H.Checkout.resume()
    {:reply, result, %{disconnect(s) | host_paused: result != :ok}}
  end

  def handle_call(_, _, s), do: {:reply, {:error, :invalid_request}, s}

  defp change_preferences(s, change, invalidate?) do
    prefs = Map.merge(Map.take(s, [:pin, :model, :auto_review]), change)

    case H.Checkout.preferences(prefs) do
      :ok ->
        s =
          if invalidate? do
            H.Session.invalidate_previews()
            disconnect(s)
          else
            s
          end

        {:reply, :ok, Map.merge(s, prefs)}

      error ->
        {:reply, error, s}
    end
  end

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

    s =
      if Map.get(s.config, :journal_format) == 1,
        do: s,
        else: %{s | host_paused: H.Registry.checkout_policy().paused}

    next = if s.config.helper || Map.has_key?(s.config, :exchange), do: poll(s), else: s
    Process.send_after(self(), :poll, max(0, 250 - (now() - started)))
    {:noreply, next}
  end

  def handle_info(_, s), do: {:noreply, s}
  defp now, do: System.monotonic_time(:millisecond)

  defp exchange(%{config: %{exchange: run}} = s, request), do: run.(s.key, request)

  defp exchange(s, request),
    do: H.Process.run(s.config.helper, ["--jarvis-exchange"], input: request, timeout: 900)

  defp poll(s) do
    verb =
      cond do
        is_nil(s.frame) -> :hello
        s.host_paused and s.frame.state in [:armed, :arming] -> :disarm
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
           frame.state != :arming or
             (not s.host_paused and
                (Map.get(s.config, :journal_format) == 1 or
                   Jarvis.snapshot(@server).mode == :running)),
         state = if(verb == :confirm_arm, do: :confirmed, else: frame.state),
         result <- Jarvis.native_state(s.gate, {state, frame.boot, frame.epoch}),
         true <-
           result in [:ok, :confirm_arm] or
             (result == {:error, :persistence_pending} and
                state in [:disarmed, :locked, :stopping]) do
      H.SourceManager.observe(frame, s.gate, %{
        key: s.key,
        session: s.session,
        helper: s.config.helper
      })

      :ok = H.Session.observe(frame, s.gate)
      next = %{s | frame: frame, live: true, transport_paused: frame.state != :armed}

      if armed?(next) and Map.get(s.config, :journal_format) != 1,
        do: publish_card(next),
        else: disconnect(next)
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
    Jarvis.native_state(s.gate, :stop)
    H.SourceManager.observe(nil, s.gate)
    H.Session.observe(nil, s.gate)
    %{disconnect(s) | frame: nil, live: false, transport_paused: true}
  end

  defp persistence_pending?(%{gate: nil}), do: false
  defp persistence_pending?(s), do: Jarvis.gate_health(s.gate).persistence_pending

  defp armed?(s),
    do:
      s.live and not s.host_paused and not s.transport_paused and
        Jarvis.gate_health(s.gate).phase == :armed

  defp route(s), do: Enum.find_value(s.routes, fn r -> if r["model"] == s.model, do: r["id"] end)

  defp world(s, project) do
    if not s.host_paused and is_binary(project),
      do: H.World.frame(@server, project),
      else: {:error, :world_unavailable}
  end

  defp publish_card(s) do
    if s.last_card && now() - s.last_card < 750, do: s, else: send_card(s)
  end

  defp send_card(s) do
    projection =
      case s.pin && Jarvis.review_card(@server, s.pin) do
        {:ok, card} -> card
        _ -> %{}
      end

    label = s.pin && Map.get(H.Registry.projects(), s.pin)

    view =
      case world(s, s.pin) do
        {:ok, value} -> value
        _ -> %{}
      end

    card = H.Card.snapshot(s.pin, label && Path.basename(label), projection, true, view)
    seq = s.wire_seq + 1
    challenge = H.id()
    request = H.Wire.review_request(s.key, s.session, seq, s.frame, challenge, card)
    s = %{s | wire_seq: seq}

    with true <- armed?(s),
         {:ok, raw} <- exchange(s, request),
         :ok <-
           H.Wire.review_response(s.key, s.session, seq, s.frame, challenge, card.revision, raw) do
      %{s | last_card: now(), card_revision: card.revision, native_card_live: true}
    else
      _ -> lost(s)
    end
  end

  defp disconnect(s) do
    %{
      s
      | last_card: nil,
        note: nil,
        last_review: nil,
        card_revision: nil,
        native_card_live: false
    }
  end
end
