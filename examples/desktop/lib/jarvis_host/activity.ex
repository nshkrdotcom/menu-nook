defmodule NookDesktop.JarvisHost.Activity do
  @moduledoc "Single native poll, consent epoch and session-review orchestration. No model or Git work in this process."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}
  @server NookDesktop.Jarvis
  @source "desktop"

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def pin(id), do: GenServer.call(__MODULE__, {:pin, id}, 10_000)
  def model(name), do: GenServer.call(__MODULE__, {:model, name}, 10_000)
  def automatic(value), do: GenServer.call(__MODULE__, {:automatic, value}, 10_000)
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
    :ok = Jarvis.configure_background(@server, nil)
    if config.helper do
      :ok = Jarvis.pause(@server)
      :ok = H.Session.invalidate_previews()
      :ok = File.write(Path.join(config.dir, "wire.key"), key)
    end
    prefs = H.Registry.preferences()
    routes = Jarvis.snapshot(@server).routes |> Enum.filter(&(&1["mode"] == "local"))
    Process.send_after(self(), :poll, 0)
    {:ok, %{config: config, key: key, session: H.id(), wire_seq: 0, generation: nil,
      seq: 0, frame: nil, pin: prefs.pin, model: prefs.model, auto_review: prefs.auto_review,
      routes: routes, note: nil, last_review: nil, card_revision: nil, native_card_live: false,
      blocked_boot: nil, host_paused: false, transport_paused: not is_nil(config.helper), live: false,
      background_route: nil, background_error: nil}}
  end

  @impl true
  def handle_call(:status, _, s), do: {:reply, Map.take(s, [:pin, :model, :routes, :auto_review,
    :live, :host_paused, :transport_paused, :native_card_live, :background_route, :background_error]), s}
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
    result = Jarvis.pause(@server)
    H.Session.invalidate_previews()
    {:reply, result, %{disconnect(s) | host_paused: true}}
  end
  def handle_call(:resume, _, s) do
    if s.transport_paused or (s.config.helper && not s.live) do
      {:reply, {:error, :native_pause_or_disconnect}, s}
    else
      {:reply, Jarvis.resume(@server), %{disconnect(s) | host_paused: false}}
    end
  end
  def handle_call(_, _, s), do: {:reply, {:error, :invalid_request}, s}

  defp change_preferences(s, change, invalidate?) do
    prefs = Map.merge(Map.take(s, [:pin, :model, :auto_review]), change)
    case H.Registry.preferences(prefs) do
      :ok ->
        s = if invalidate? do
          H.Session.invalidate_previews()
          disconnect(s)
        else
          s
        end
        {:reply, :ok, Map.merge(s, prefs)}
      error -> {:reply, error, s}
    end
  end

  @impl true
  def handle_info(:poll, s) do
    next = if s.config.helper, do: poll(s), else: s
    Process.send_after(self(), :poll, 2_000)
    {:noreply, next}
  end

  defp poll(s) do
    seq = s.wire_seq + 1
    reminder = pending(s)
    started = System.monotonic_time(:millisecond)
    request = H.Wire.request(s.key, s.session, seq, if(s.frame, do: s.frame.boot, else: nil), reminder)
    s = %{s | wire_seq: seq}
    with {:ok, raw} <- H.Process.run(s.config.helper, ["--jarvis-exchange"], input: request, timeout: 2_500),
         {:ok, frame} <- H.Wire.response(s.key, s.session, seq, raw),
         true <- System.monotonic_time(:millisecond) - started <= 3_000,
         true <- is_nil(frame.accepted) or frame.accepted == reminder,
         true <- fresh?(s.frame, frame) do
      s |> apply_frame(frame, reminder) |> maybe_review() |> publish_card()
    else
      _ -> lost(s)
    end
  end

  defp armed?(s), do: s.live and not s.host_paused and not s.transport_paused and not is_nil(s.generation)
  defp route(s), do: Enum.find_value(s.routes, fn r -> if r["model"] == s.model, do: r["id"] end)

  defp world(s, project) do
    if armed?(s) and is_binary(project) and s.pin == project,
      do: H.World.frame(@server, project),
      else: {:error, :world_requires_armed_pin}
  end

  # Enable before ingesting the first frame, so a normal active -> idle
  # transition admits cognition without a separate manual review request.
  defp sync_background(s) do
    desired = H.World.background_route(s.routes, s.model, s.auto_review,
      s.live and not s.host_paused and not s.transport_paused and is_binary(s.pin))
    if desired == s.background_route do
      s
    else
      case Jarvis.configure_background(@server, desired) do
        :ok -> %{s | background_route: desired, background_error: nil}
        {:error, reason} ->
          Jarvis.configure_background(@server, nil)
          %{s | background_route: nil, background_error: reason}
      end
    end
  end

  defp maybe_review(%{auto_review: true, pin: pin} = s) when is_binary(pin) do
    if armed?(s) do
      case Jarvis.review(@server, pin, route(s), :automatic, s.note) do
        {:ok, %{"id" => id}} when id != s.last_review -> %{s | note: nil, last_review: id}
        _ -> s
      end
    else
      s
    end
  end
  defp maybe_review(s), do: s

  defp publish_card(%{frame: nil} = s), do: s
  defp publish_card(s) do
    card = cond do
      s.blocked_boot == s.frame.boot and not s.frame.paused -> H.Card.rearm()
      s.frame.paused -> nil
      true ->
        projection = if s.pin && armed?(s) do
          case Jarvis.review_card(@server, s.pin) do
            {:ok, card} -> card
            _ -> %{}
          end
        else
          %{}
        end
        label = if s.pin, do: Map.get(H.Registry.projects(), s.pin), else: nil
        view = case world(s, s.pin) do
          {:ok, value} -> value
          _ -> %{}
        end
        H.Card.snapshot(s.pin, label && Path.basename(label), projection, armed?(s), view)
    end
    if card do
      seq = s.wire_seq + 1
      request = H.Wire.review_request(s.key, s.session, seq, s.frame.boot, card, s.card_revision)
      s = %{s | wire_seq: seq}
      with {:ok, raw} <- H.Process.run(s.config.helper, ["--jarvis-exchange"], input: request, timeout: 2_500),
           :ok <- H.Wire.review_response(s.key, s.session, seq, s.frame.boot, card.revision, raw) do
        %{s | card_revision: card.revision, native_card_live: true}
      else
        _ -> %{s | card_revision: nil, native_card_live: false}
      end
    else
      %{s | card_revision: nil, native_card_live: false}
    end
  end

  defp pending(s) do
    if armed?(s) do
      case Jarvis.outbox(@server) do
        {:ok, events} -> Enum.find_value(events, fn e -> if e["delivery"] == "pending", do: e["id"] end)
        _ -> nil
      end
    end
  end

  def fresh?(nil, _), do: true
  def fresh?(%{boot: boot, revision: old} = a, %{boot: boot, revision: new} = b),
    do: new > old or (new == old and {a.state, a.engaged, a.paused} == {b.state, b.engaged, b.paused})
  def fresh?(_, _), do: true

  defp lost(s) do
    if s.live do
      Jarvis.pause(@server)
      H.Session.invalidate_previews()
    end
    %{disconnect(s) | live: false, transport_paused: true,
      blocked_boot: if(s.frame, do: s.frame.boot, else: nil)}
  end

  defp apply_frame(s, f, reminder) do
    changed_boot = not is_nil(s.frame) and s.frame.boot != f.boot
    gap = not is_nil(s.frame) and s.frame.boot == f.boot and f.revision > s.frame.revision + 1
    invalid = gap or (is_nil(s.frame) and not f.paused) or f.state in [:locked, :unknown] and not f.paused
    blocked = invalid or (s.blocked_boot == f.boot and not f.paused)
    if changed_boot or invalid or f.paused and not s.transport_paused do
      Jarvis.pause(@server)
      H.Session.invalidate_previews()
    end
    s = if changed_boot or invalid or f.paused, do: disconnect(s), else: s
    cond do
      f.paused -> %{s | frame: f, live: true, transport_paused: true, blocked_boot: nil}
      blocked -> %{disconnect(s) | frame: f, live: true, transport_paused: true, blocked_boot: f.boot}
      s.host_paused -> %{s | frame: f, live: true, transport_paused: false, blocked_boot: nil}
      true ->
        resume = if s.transport_paused or changed_boot, do: Jarvis.resume(@server), else: :ok
        if resume == :ok do
          if not is_nil(reminder) and f.accepted == reminder and not changed_boot,
            do: Jarvis.acknowledge_notification(@server, reminder, "delivered_to_host")
          s = %{s | live: true, transport_paused: false, blocked_boot: nil}
          next = s |> sync_background() |> translate(f)
          if next.generation, do: %{next | frame: f}, else: lost(%{next | frame: f})
        else
          lost(%{s | frame: f})
        end
    end
  end

  defp translate(s, f) do
    case H.World.ingest(@server, @source, s.generation, s.seq, s.pin, f, s.frame) do
      {:ok, generation, seq} -> %{s | generation: generation, seq: seq}
      _ -> disconnect(s)
    end
  end

  defp disconnect(s) do
    # Revoke the background route before dropping its source generation.
    Jarvis.configure_background(@server, nil)
    if s.generation, do: Jarvis.disconnect_source(@server, @source, s.generation)
    %{s | generation: nil, seq: 0, note: nil, last_review: nil, card_revision: nil,
      native_card_live: false, background_route: nil, background_error: nil}
  end
end
