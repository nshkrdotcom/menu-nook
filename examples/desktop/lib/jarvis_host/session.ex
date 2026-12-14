defmodule NookDesktop.JarvisHost.Session do
  @moduledoc "Local browser sessions and session-bound exact approvals."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def observe(server \\ __MODULE__, frame, gate),
    do: GenServer.call(server, {:observe, frame, gate})

  def open(server \\ __MODULE__), do: GenServer.call(server, :open)

  def correct_task(token, scope, task, revision, correction),
    do:
      GenServer.call(
        __MODULE__,
        {:view, token, {:correct_task, scope, task, revision, correction}}
      )

  def select_memory(token, scope, task, revision, claim),
    do:
      GenServer.call(
        __MODULE__,
        {:view, token, {:select_memory, scope, task, revision, claim}},
        15_000
      )

  def resume_task(token, scope, task, cut, until_us),
    do:
      GenServer.call(
        __MODULE__,
        {:view, token, {:resume_task, scope, task, cut, until_us}},
        15_000
      )

  def answer(token, scope, question),
    do: GenServer.call(__MODULE__, {:view, token, {:answer, scope, question}}, 15_000)

  def synthesize_answer(token, scope, question),
    do: GenServer.call(__MODULE__, {:view, token, {:synthesize_answer, scope, question}}, 35_000)

  def semantic_answer(token, scope, question),
    do: GenServer.call(__MODULE__, {:view, token, {:semantic_answer, scope, question}}, 15_000)

  def working(token, scope),
    do: GenServer.call(__MODULE__, {:view, token, {:working, scope}}, 15_000)

  def timeline(token, scope, request),
    do: GenServer.call(__MODULE__, {:view, token, {:timeline, scope, request}}, 15_000)

  def forget_preview(token, original),
    do: GenServer.call(__MODULE__, {:forget_preview, token, original}, 12_000)

  def forget_confirm(token, id),
    do: GenServer.call(__MODULE__, {:forget_confirm, token, id}, 245_000)

  def limits_review(token), do: GenServer.call(__MODULE__, {:limits_review, token}, 15_000)

  def limits_confirm(token, id, limits),
    do: GenServer.call(__MODULE__, {:limits_confirm, token, id, limits}, 30_000)

  def backups(token), do: GenServer.call(__MODULE__, {:backups, token}, 15_000)

  def retire_preview(token, backup),
    do: GenServer.call(__MODULE__, {:retire_preview, token, backup}, 245_000)

  def retire_confirm(token, id),
    do: GenServer.call(__MODULE__, {:retire_confirm, token, id}, 245_000)

  def backup_create(token), do: GenServer.call(__MODULE__, {:backup_create, token}, 245_000)

  def restore_preview(token, backup),
    do: GenServer.call(__MODULE__, {:restore_preview, token, backup}, 245_000)

  def restore_confirm(token, id),
    do: GenServer.call(__MODULE__, {:restore_confirm, token, id}, 245_000)

  def clock_preview(token), do: GenServer.call(__MODULE__, {:clock_preview, token}, 15_000)

  def clock_confirm(token, id),
    do: GenServer.call(__MODULE__, {:clock_confirm, token, id}, 15_000)

  def activity(token), do: GenServer.call(__MODULE__, {:view, token, :activity})

  def history(token, query \\ nil),
    do: GenServer.call(__MODULE__, {:view, token, {:editor, query}}, 15_000)

  def view(token, handle), do: GenServer.call(__MODULE__, {:view, token, handle})
  def get(server \\ __MODULE__, token), do: GenServer.call(server, {:get, token})
  def remember(token, preview), do: GenServer.call(__MODULE__, {:remember, token, preview})

  def decide(token, id, digest, yes),
    do: GenServer.call(__MODULE__, {:decide, token, id, digest, yes})

  def invalidate_previews, do: GenServer.call(__MODULE__, :invalidate_previews)

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :expire, 1_000)

    {:ok,
     %{
       activity: Keyword.get(opts, :activity, H.Activity),
       session: nil,
       previews: %{},
       binding: nil,
       deadline: nil,
       gate: nil,
       native: nil,
       requests: %{}
     }}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp revoke_previews(s) do
    if pid = Process.whereis(H.ActivityLab.Session), do: GenServer.cast(pid, :authority_changed)

    Enum.each(Map.keys(s.previews), fn id ->
      try do
        Jarvis.deny(@server, id)
      catch
        :exit, _ -> :ok
      end
    end)

    Enum.each(s.requests, fn {id, pending} ->
      _ = :gen_server.receive_response(id, 0)
      GenServer.reply(pending.from, {:error, :denied})
    end)

    %{s | session: nil, previews: %{}, requests: %{}}
    |> Map.drop([:clock_id, :forget_id, :restore_id, :retire_id, :limits_id])
  end

  defp expire(s) do
    s =
      if s.deadline && (now() >= s.deadline or not Process.alive?(s.native)) do
        revoke_previews(%{s | binding: nil, deadline: nil, gate: nil})
      else
        s
      end

    requests =
      Enum.reduce(s.requests, %{}, fn {id, pending}, acc ->
        if pending.expires <= now() or not Process.alive?(elem(pending.from, 0)) do
          _ = :gen_server.receive_response(id, 0)
          GenServer.reply(pending.from, {:error, :denied})
          acc
        else
          Map.put(acc, id, pending)
        end
      end)

    %{
      s
      | previews: Map.reject(s.previews, fn {_, p} -> p.expires <= now() end),
        requests: requests
    }
  end

  @impl true
  def handle_info(:expire, s) do
    Process.send_after(self(), :expire, 1_000)
    {:noreply, expire(s)}
  end

  def handle_info(message, s) do
    # Match the response before expiry abandons its request alias. Heartbeats
    # and session revocation remain responsive while the gate reads evidence.
    matched =
      Enum.find_value(s.requests, fn {id, pending} ->
        case :gen_server.check_response(message, id) do
          {:reply, result} -> {id, pending, result}
          {:error, _} -> {id, pending, {:error, :unavailable}}
          :no_reply -> nil
        end
      end)

    case matched do
      {id, pending, result} ->
        next = expire(%{s | requests: Map.delete(s.requests, id)})

        valid =
          valid?(next, pending.token) and next.binding == pending.binding and
            now() < pending.expires

        if valid do
          {reply, next} = maintenance_reply(pending, result, next)
          GenServer.reply(pending.from, reply)
          {:noreply, next}
        else
          GenServer.reply(pending.from, {:error, :denied})
          {:noreply, next}
        end

      nil ->
        {:noreply, expire(s)}
    end
  end

  @impl true
  def handle_call({:observe, frame, gate}, {pid, _}, s) do
    if GenServer.whereis(s.activity) == pid do
      observe_native(frame, gate, pid, expire(s))
    else
      {:reply, {:error, :denied}, s}
    end
  end

  # A local browser can reopen the same desktop without invalidating other tabs.
  # The native binding owns the lifetime of forms and pending operations.
  def handle_call(:open, _, s) do
    case expire(s) do
      %{binding: nil} = next ->
        {:reply, {:error, :unavailable}, next}

      next ->
        session = next.session || %{token: H.id() <> H.id(), csrf: H.id()}
        {:reply, {:ok, session, next.previews}, %{next | session: session}}
    end
  end

  # The experiment is subordinate to this registered session principal.
  # Neither a browser nor a replay producer can issue model work directly.
  def handle_call(:activity_lab_binding, {pid, _}, s) do
    s = expire(s)

    reply =
      case s.binding do
        {_, gate, boot, epoch, :armed} when is_pid(gate) ->
          if pid == Process.whereis(H.ActivityLab.Session) and
               Jarvis.gate_health(gate).phase == :armed,
             do: {:ok, {boot, epoch}, gate},
             else: {:error, :denied}

        _ ->
          {:error, :unavailable}
      end

    {:reply, reply, s}
  catch
    :exit, _ -> {:reply, {:error, :unavailable}, s}
  end

  def handle_call({:activity_lab_issue, binding, run, interval, packet}, {pid, _}, s) do
    s = expire(s)

    reply =
      case s.binding do
        {_, gate, boot, epoch, :armed} when binding == {boot, epoch} ->
          if pid == Process.whereis(H.ActivityLab.Session),
            do: Jarvis.interpret_activity_lab(gate, binding, run, interval, packet, pid),
            else: {:error, :denied}

        _ ->
          {:error, :denied}
      end

    {:reply, reply, s}
  catch
    :exit, _ -> {:reply, {:error, :unavailable}, s}
  end

  def handle_call({:activity_lab_invalidate, binding, run}, {pid, _}, s) do
    if pid == Process.whereis(H.ActivityLab.Session) and is_pid(s.gate) do
      _ = GenServer.call(s.gate, {:experiment_invalidate, binding, run})
    end

    {:reply, :ok, s}
  catch
    :exit, _ -> {:reply, :ok, s}
  end

  def handle_call({:activity_lab_view, token}, {pid, _}, s) do
    s = expire(s)

    reply =
      case s.binding do
        {_, gate, boot, epoch, :armed} ->
          if pid == Process.whereis(H.ActivityLab.Session) and valid?(s, token) and
               Jarvis.gate_health(gate).phase == :armed,
             do: {:ok, {boot, epoch}},
             else: {:error, :denied}

        _ ->
          {:error, :denied}
      end

    {:reply, reply, s}
  catch
    :exit, _ -> {:reply, {:error, :unavailable}, s}
  end

  def handle_call({:view, token, handle}, from, s) do
    s = expire(s)

    if valid?(s, token) and is_pid(s.gate) and map_size(s.requests) < 4 do
      actor = Base.encode16(:crypto.hash(:sha256, token), case: :lower)
      nonce = H.id()

      message =
        view_request(handle, actor, nonce)

      id = :gen_server.send_request(s.gate, message)

      pending = %{
        from: from,
        token: token,
        binding: s.binding,
        actor: actor,
        nonce: nonce,
        expires: now() + if(match?({:synthesize_answer, _, _}, handle), do: 30_000, else: 10_000)
      }

      {:noreply, put_in(s.requests[id], pending)}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:read_permit, nonce, actor}, _, s) do
    s = expire(s)

    valid =
      Enum.any?(s.requests, fn {_, p} ->
        p.nonce == nonce and p.actor == actor and p.binding == s.binding and valid?(s, p.token)
      end)

    {:reply, if(valid, do: :ok, else: {:error, :denied}), s}
  end

  def handle_call({:forget_preview, token, original}, from, s),
    do:
      maintenance_request(s, from, token, {:forget_preview, original}, :forget_id, false, 10_000)

  def handle_call({:forget_confirm, token, id}, from, s),
    do: maintenance_request(s, from, token, {:forget_confirm, id}, :forget_id, true, 240_000)

  def handle_call({:limits_review, token}, from, s),
    do: maintenance_request(s, from, token, :limits_review, :limits_id, false, 10_000)

  def handle_call({:limits_confirm, token, id, limits}, from, s),
    do:
      maintenance_request(s, from, token, {:limits_confirm, id, limits}, :limits_id, true, 25_000)

  def handle_call({:backups, token}, from, s),
    do: maintenance_request(s, from, token, :backups, nil, false, 10_000)

  def handle_call({:retire_preview, token, backup}, from, s),
    do: maintenance_request(s, from, token, {:retire_preview, backup}, :retire_id, false, 240_000)

  def handle_call({:retire_confirm, token, id}, from, s),
    do: maintenance_request(s, from, token, {:retire_confirm, id}, :retire_id, true, 240_000)

  def handle_call({:backup_create, token}, from, s),
    do: maintenance_request(s, from, token, :backup_create, nil, false, 240_000)

  def handle_call({:restore_preview, token, backup}, from, s),
    do:
      maintenance_request(s, from, token, {:restore_preview, backup}, :restore_id, false, 240_000)

  def handle_call({:restore_confirm, token, id}, from, s),
    do: maintenance_request(s, from, token, {:restore_confirm, id}, :restore_id, true, 240_000)

  def handle_call({:clock_preview, token}, from, s),
    do: maintenance_request(s, from, token, :clock_preview, :clock_id, false, 10_000)

  def handle_call({:clock_confirm, token, id}, from, s),
    do: maintenance_request(s, from, token, {:clock_confirm, id}, :clock_id, true, 10_000)

  def handle_call(:invalidate_previews, _, s), do: {:reply, :ok, %{s | previews: %{}}}

  def handle_call({:get, token}, _, s) do
    s = expire(s)

    reply =
      if valid?(s, token), do: {:ok, s.session, s.previews}, else: {:error, :unauthenticated}

    {:reply, reply, s}
  end

  def handle_call({:remember, token, p}, _, s) do
    s = expire(s)

    if valid?(s, token) and map_size(s.previews) < 8 do
      entry = %{digest: p.digest, body: p.preview, expires: now() + p.expires_in_ms}
      {:reply, :ok, %{s | previews: Map.put(s.previews, p.operation_id, entry)}}
    else
      Jarvis.deny(@server, p.operation_id)
      {:reply, {:error, :preview_denied}, s}
    end
  end

  def handle_call({:decide, token, id, digest, yes}, _, s) do
    s = expire(s)

    with true <- valid?(s, token), %{digest: ^digest} <- s.previews[id] do
      result = if yes, do: Jarvis.confirm(@server, id, digest), else: Jarvis.deny(@server, id)
      {:reply, result, %{s | previews: Map.delete(s.previews, id)}}
    else
      _ ->
        # Only replay an already durable matching receipt, never confirm an
        # unseen pending preview after its browser binding was removed.
        result =
          if valid?(s, token) and yes do
            confirm_job(id, digest)
          else
            {:error, :preview_denied}
          end

        {:reply, result, s}
    end
  end

  defp maintenance_request(s, from, token, message, key, confirm?, duration) do
    s = expire(s)

    valid =
      valid?(s, token) and map_size(s.requests) < 4 and
        (not confirm? or (is_binary(elem(message, 1)) and Map.get(s, key) == elem(message, 1)))

    s = if key, do: Map.delete(s, key), else: s

    if valid do
      id = :gen_server.send_request(H.ProfileOwner, message)

      pending = %{
        from: from,
        token: token,
        binding: s.binding,
        actor: nil,
        nonce: nil,
        expires: now() + duration,
        maintenance_preview: if(confirm?, do: nil, else: key)
      }

      {:noreply, put_in(s.requests[id], pending)}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  defp maintenance_reply(%{maintenance_preview: key}, {:ok, %{id: id}} = result, s)
       when not is_nil(key),
       do: {result, Map.put(s, key, id)}

  defp maintenance_reply(_, result, s), do: {result, s}

  defp update_binding(%{binding: binding} = s, binding), do: s
  defp update_binding(s, _), do: revoke_previews(s)

  defp valid?(%{session: %{token: expected}}, token)
       when is_binary(token) and byte_size(token) == byte_size(expected),
       do: Plug.Crypto.secure_compare(expected, token)

  defp valid?(_, _), do: false

  defp view_request(:activity, _actor, _nonce) do
    :current_activity
  end

  defp view_request({:working, scope}, _actor, _nonce) do
    {:current_work, scope}
  end

  defp view_request({:timeline, scope, request}, actor, _nonce) do
    {:timeline, scope, Map.put(request, :actor, actor)}
  end

  defp view_request({kind, scope, question}, actor, nonce)
       when kind in [:semantic_answer, :synthesize_answer] do
    {kind, scope, question, actor, nonce}
  end

  defp view_request({:editor, query}, _actor, _nonce) do
    {:editor_history, query}
  end

  defp view_request({:correct_task, _, _, _, _} = handle, _actor, _nonce) do
    handle
  end

  defp view_request({:select_memory, _, _, _, _} = handle, _actor, _nonce) do
    handle
  end

  defp view_request({:resume_task, _, _, _, _} = handle, _actor, _nonce) do
    handle
  end

  defp view_request({:answer, _, _} = handle, _actor, _nonce) do
    handle
  end

  defp view_request(handle, _actor, _nonce) do
    {:view, handle}
  end

  defp confirm_job(id, digest) do
    case Jarvis.job(@server, id) do
      {:ok, %{job: %{"digest" => ^digest}, receipt: receipt}} when not is_nil(receipt) ->
        Jarvis.confirm(@server, id, digest)

      _ ->
        {:error, :preview_denied}
    end
  end

  defp observe_native(frame, gate, pid, s) do
    if is_nil(frame) or frame.state in [:locked, :stopping, :arming] do
      {:reply, :ok, revoke_previews(%{s | binding: nil, deadline: nil, gate: nil})}
    else
      binding = {pid, gate, frame.boot, frame.epoch, frame.state}
      notify_lab_binding(s.binding, binding)
      s = update_binding(s, binding)
      {:reply, :ok, %{s | binding: binding, gate: gate, native: pid, deadline: now() + 2_000}}
    end
  end

  defp notify_lab_binding(previous, binding) when previous != binding do
    if lab = Process.whereis(H.ActivityLab.Session), do: GenServer.cast(lab, :authority_changed)
  end

  defp notify_lab_binding(_, _), do: :ok
end
