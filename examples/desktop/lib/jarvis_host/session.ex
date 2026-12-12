defmodule NookDesktop.JarvisHost.Session do
  @moduledoc "Local browser sessions and session-bound exact approvals."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}
  @session_ms 30 * 60 * 1000
  @server NookDesktop.Jarvis

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)
  def observe(frame, gate), do: GenServer.call(__MODULE__, {:observe, frame, gate})
  def pair(code), do: GenServer.call(__MODULE__, {:pair, code})
  def activity(token), do: GenServer.call(__MODULE__, {:view, token, :activity})
  def history(token, query \\ nil), do: GenServer.call(__MODULE__, {:view, token, {:editor, query}})
  def view(token, handle), do: GenServer.call(__MODULE__, {:view, token, handle})
  def get(token), do: GenServer.call(__MODULE__, {:get, token})
  def remember(token, preview), do: GenServer.call(__MODULE__, {:remember, token, preview})
  def decide(token, id, digest, yes), do: GenServer.call(__MODULE__, {:decide, token, id, digest, yes})
  def revoke(token), do: GenServer.call(__MODULE__, {:revoke, token})
  def invalidate_previews, do: GenServer.call(__MODULE__, :invalidate_previews)

  @impl true
  def init(_) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :expire, 1_000)
    {:ok, %{session: nil, previews: %{}, binding: nil, pending: nil,
            last_pair: nil, deadline: nil, gate: nil, native: nil}}
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp revoke_previews(s) do
    Enum.each(Map.keys(s.previews), fn id ->
      try do
        Jarvis.deny(@server, id)
      catch
        :exit, _ -> :ok
      end
    end)
    %{s | session: nil, previews: %{}}
  end

  defp expire(s) do
    s = if s.deadline && (now() >= s.deadline or not Process.alive?(s.native)) do
      revoke_previews(%{s | binding: nil, deadline: nil, pending: nil, gate: nil})
    else
      s
    end
    s = if s.session && s.session.expires <= now(), do: revoke_previews(s), else: s
    %{s | previews: Map.reject(s.previews, fn {_, p} -> p.expires <= now() end)}
  end

  @impl true
  def handle_info(:expire, s) do
    Process.send_after(self(), :expire, 1_000)
    {:noreply, expire(s)}
  end

  @impl true
  def handle_call({:observe, frame, gate}, {pid, _}, s) do
    if Process.whereis(H.Activity) == pid do
      s = expire(s)
      if is_nil(frame) or frame.state in [:locked, :stopping, :arming] do
        {:reply, :ok, revoke_previews(%{s | binding: nil, pending: nil, deadline: nil, gate: nil})}
      else
        binding = {pid, gate, frame.boot, frame.epoch, frame.state}
        s = update_binding(s, binding)
        pending = pending_pair(s, frame.pair)
        {:reply, :ok, %{s | binding: binding, pending: pending, gate: gate, native: pid,
                        last_pair: frame.pair || s.last_pair, deadline: now() + 2_000}}
      end
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:pair, code}, _, s) do
    s = expire(s)
    with {expected, deadline} <- s.pending,
         true <- now() < deadline and is_binary(code) and byte_size(code) == 32,
         true <- Regex.match?(~r/\A[0-9a-f]+\z/, code),
         digest = binary_part(:crypto.hash(:sha256, code), 0, 16),
         true <- Plug.Crypto.secure_compare(expected, Base.encode16(digest, case: :lower)) do
      s = revoke_previews(s)
      session = %{token: H.id() <> H.id(), csrf: H.id(), expires: now() + @session_ms}
      {:reply, {:ok, session}, %{s | session: session, pending: nil}}
    else
      _ -> {:reply, {:error, :unauthenticated}, s}
    end
  end

  def handle_call({:view, token, handle}, _, s) do
    s = expire(s)
    if valid?(s, token) and is_pid(s.gate) do
      value = case handle do
        :activity -> Jarvis.current_activity(s.gate)
        {:editor, query} -> Jarvis.editor_history(s.gate, query)
        _ -> Jarvis.live_view(s.gate, handle)
      end
      s = expire(s)
      {:reply, if(valid?(s, token), do: value, else: {:error, :denied}), s}
    else
      {:reply, {:error, :denied}, s}
    end
  end

  def handle_call(:invalidate_previews, _, s), do: {:reply, :ok, %{s | previews: %{}}}

  def handle_call({:get, token}, _, s) do
    s = expire(s)
    reply = if valid?(s, token), do: {:ok, s.session, s.previews}, else: {:error, :unauthenticated}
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
        result = if valid?(s, token) and yes do
          case Jarvis.job(@server, id) do
            {:ok, %{job: %{"digest" => ^digest}, receipt: receipt}} when not is_nil(receipt) ->
              Jarvis.confirm(@server, id, digest)
            _ -> {:error, :preview_denied}
          end
        else
          {:error, :preview_denied}
        end
        {:reply, result, s}
    end
  end
  def handle_call({:revoke, token}, _, s) do
    {:reply, :ok, if(valid?(s, token), do: revoke_previews(s), else: s)}
  end

  defp update_binding(%{binding: binding} = s, binding), do: s
  defp update_binding(s, _), do: revoke_previews(%{s | pending: nil})

  defp pending_pair(_, nil), do: nil
  defp pending_pair(%{last_pair: pair, pending: pending}, pair), do: pending
  defp pending_pair(_, pair), do: {pair, now() + 60_000}

  defp valid?(%{session: %{token: expected}}, token) when is_binary(token) and byte_size(token) == byte_size(expected),
    do: Plug.Crypto.secure_compare(expected, token)
  defp valid?(_, _), do: false
end
