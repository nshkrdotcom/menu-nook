defmodule NookDesktop.JarvisHost.Session do
  @moduledoc "Local browser sessions and session-bound exact approvals."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}
  @session_ms 30 * 60 * 1000
  @server NookDesktop.Jarvis

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)
  def open, do: GenServer.call(__MODULE__, :open)
  def get(token), do: GenServer.call(__MODULE__, {:get, token})
  def remember(token, preview), do: GenServer.call(__MODULE__, {:remember, token, preview})
  def decide(token, id, digest, yes), do: GenServer.call(__MODULE__, {:decide, token, id, digest, yes})
  def revoke(token), do: GenServer.call(__MODULE__, {:revoke, token})
  def invalidate_previews, do: GenServer.call(__MODULE__, :invalidate_previews)

  @impl true
  def init(_) do
    Process.flag(:sensitive, true)
    Process.send_after(self(), :expire, 1_000)
    {:ok, %{session: nil, previews: %{}}}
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
    s = if s.session && s.session.expires <= now(), do: revoke_previews(s), else: s
    %{s | previews: Map.reject(s.previews, fn {_, p} -> p.expires <= now() end)}
  end

  @impl true
  def handle_info(:expire, s) do
    Process.send_after(self(), :expire, 1_000)
    {:noreply, expire(s)}
  end

  @impl true
  def handle_call(:open, _, s) do
    s = revoke_previews(s)
    session = %{token: H.id() <> H.id(), csrf: H.id(), expires: now() + @session_ms}
    {:reply, {:ok, session}, %{s | session: session}}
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

  defp valid?(%{session: %{token: expected}}, token) when is_binary(token) and byte_size(token) == byte_size(expected),
    do: Plug.Crypto.secure_compare(expected, token)
  defp valid?(_, _), do: false
end
