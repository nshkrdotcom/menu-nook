defmodule Nook.Provider do
  @moduledoc "Expose a snapshot and a set of actions from an independently running OTP app."
  @callback snapshot() :: %{status: String.t(), actions: [map()]}
  @callback invoke(String.t(), map() | nil) :: :ok | {:error, term()}

  use GenServer
  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{opts: opts, server: nil}, {:continue, :listen}}
  end

  @impl true
  def handle_continue(:listen, state) do
    config = %{
      handler: Keyword.fetch!(state.opts, :handler),
      instance: Keyword.fetch!(state.opts, :instance),
      token: Keyword.fetch!(state.opts, :token),
      boot: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    }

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
  def handle_info({:EXIT, pid, reason}, %{server: pid} = state) when is_pid(pid) do
    Logger.warning("Nook provider endpoint stopped: #{inspect(reason)}")
    {:noreply, %{state | server: nil}}
  end
end
