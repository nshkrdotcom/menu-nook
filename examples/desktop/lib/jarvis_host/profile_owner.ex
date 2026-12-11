defmodule NookDesktop.JarvisHost.ProfileOwner do
  @moduledoc "Own the disposable gate and register the actual supervised host processes."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, [Jarvis, Jarvis.ProfileGate]}

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def bind, do: GenServer.call(__MODULE__, :bind)
  def instance, do: GenServer.call(__MODULE__, :instance)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    journal = case Map.get(config, :journal) do
      nil -> nil
      value ->
        {:ok, selected} = H.SettingsSnapshot.selected(config, value)
        selected
    end
    cap = :crypto.strong_rand_bytes(32)
    {:ok, gate} = Jarvis.ProfileGate.start_link(%{owner: self(), capability: cap,
      grants: Map.get(config, :live_grants, %{}), journal: journal})
    Process.monitor(gate)
    {:ok, %{cap: cap, gate: gate, native: nil}}
  end

  @impl true
  def handle_call(:instance, _, s), do: {:reply, s.gate, s}
  def handle_call(:bind, {pid, _}, s) do
    cond do
      pid != Process.whereis(H.Activity) -> {:reply, {:error, :denied}, s}
      s.native == pid -> {:reply, {:ok, s.gate}, s}
      is_nil(s.cap) -> {:reply, :retry, s}
      true ->
        :ok = Jarvis.register_host(s.gate, s.cap, Process.whereis(H.Session),
          Process.whereis(H.SourceManager), pid)
        {:reply, {:ok, s.gate}, %{s | cap: nil, native: pid}}
    end
  end

  @impl true
  def handle_info({:register_gate, gate, cap}, %{gate: gate} = s),
    do: {:noreply, %{s | cap: cap, native: nil}}
  def handle_info({:DOWN, _, :process, gate, _}, %{gate: gate} = s),
    do: {:stop, :gate_lost, s}
  def handle_info(_, s), do: {:noreply, s}
end

defmodule NookDesktop.JarvisHost.SourceManager do
  @moduledoc "Open only a configured stream, with the registered reader as lease owner."
  use GenServer
  @compile {:no_warn_undefined, Jarvis}

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def delegate(gate, key), do: GenServer.call(__MODULE__, {:delegate, gate, key})

  @impl true
  def init(config), do: {:ok, Map.get(config, :live_grants, %{})}

  @impl true
  def handle_call({:delegate, gate, {scope, source, stream} = key}, {pid, _}, grants) do
    case grants[key] do
      %{reader: ^pid} ->
        if gate == NookDesktop.JarvisHost.ProfileOwner.instance() do
          {:reply, Jarvis.delegate_source(gate, pid, scope, source, stream), grants}
        else
          {:reply, {:error, :denied}, grants}
        end
      _ -> {:reply, {:error, :denied}, grants}
    end
  end
end
