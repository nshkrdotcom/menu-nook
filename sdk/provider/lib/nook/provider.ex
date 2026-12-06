defmodule Nook.Provider do
  @moduledoc "Expose a snapshot and a set of actions from an independently running OTP app."
  @callback snapshot() :: %{status: String.t(), actions: [map()]}
  @callback invoke(String.t(), map() | nil) :: :ok | {:error, term()}
  @callback handle_capture(map()) :: :ok
  @optional_callbacks [handle_capture: 1]

  use GenServer
  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def notify(instance, title, body, level \\ "info")
      when is_binary(instance) and is_binary(title) and is_binary(body) do
    broadcast(instance, %{type: "notify", title: title, body: body, level: level})
  end

  def push_view(instance) when is_binary(instance) do
    broadcast(instance, %{type: "view_updated"})
  end

  defp broadcast(instance, payload) do
    case :persistent_term.get({__MODULE__, instance}, nil) do
      pid when is_pid(pid) ->
        send(pid, {:broadcast, payload})
        :ok

      _ ->
        {:error, :not_running}
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{opts: opts, server: nil, instance: nil, sockets: MapSet.new()}, {:continue, :listen}}
  end

  @impl true
  def handle_continue(:listen, state) do
    config = %{
      owner: self(),
      handler: Keyword.fetch!(state.opts, :handler),
      instance: Keyword.fetch!(state.opts, :instance),
      token: Keyword.fetch!(state.opts, :token),
      boot: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    }

    :persistent_term.put({__MODULE__, config.instance}, self())
    state = %{state | instance: config.instance}

    if is_binary(config.token) and byte_size(config.token) in 32..63 and
         Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, config.token) do
      listen(config, state)
    else
      Logger.warning("Nook provider endpoint disabled: configure a local credential")
      {:noreply, state}
    end
  end

  defp listen(config, state) do
    result =
      Bandit.start_link(
        plug: {Nook.Provider.Router, config},
        ip: {127, 0, 0, 1},
        port: Keyword.fetch!(state.opts, :port),
        thousand_island_options: [num_acceptors: 1, num_connections: 8, read_timeout: 2_000],
        http_options: [compress: false],
        websocket_options: [compress: false, max_frame_size: 65_536, max_fragmented_message_size: 65_536],
        http_2_options: [enabled: false]
      )

    case result do
      {:ok, pid} ->
        {:noreply, %{state | server: pid}}

      {:error, reason} ->
        Logger.warning("Nook provider endpoint unavailable: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:socket_join, pid}, state) when is_pid(pid) do
    Process.monitor(pid)
    {:noreply, %{state | sockets: MapSet.put(state.sockets, pid)}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, %{state | sockets: MapSet.delete(state.sockets, pid)}}
  end

  def handle_info({:broadcast, payload}, state) do
    Enum.each(state.sockets, &send(&1, {:push_json, payload}))
    {:noreply, state}
  end

  def handle_info({:EXIT, pid, reason}, %{server: pid} = state) when is_pid(pid) do
    Logger.warning("Nook provider endpoint stopped: #{inspect(reason)}")
    {:noreply, %{state | server: nil}}
  end

  @impl true
  def terminate(_reason, %{instance: instance}) when is_binary(instance) do
    :persistent_term.erase({__MODULE__, instance})
    :ok
  end

  def terminate(_reason, _state), do: :ok
end
