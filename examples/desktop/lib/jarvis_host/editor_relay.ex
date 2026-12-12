defmodule NookDesktop.JarvisHost.EditorRelay do
  @moduledoc "One bounded authenticated socket per explicitly enrolled isolated editor session."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H
  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def take(id), do: GenServer.call(__MODULE__, {:take, id})

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    ids = for {_, %{adapter: H.EditorSource, id: id}} <- Map.get(config, :sources, %{}), do: id

    listener =
      if ids != [] do
        {:ok, socket} =
          :gen_tcp.listen(47_293, [
            :binary,
            active: false,
            ip: {127, 0, 0, 1},
            packet: :line,
            packet_size: 256,
            backlog: 1,
            reuseaddr: false,
            send_timeout: 500,
            send_timeout_close: true
          ])

        owner = self()
        spawn_link(fn -> accept(socket, owner) end)
        socket
      end

    {:ok, %{ids: ids, listener: listener, socket: nil}}
  end

  defp accept(listener, owner) do
    Process.flag(:sensitive, true)

    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        nonce = H.id()

        result =
          with :ok <- :gen_tcp.send(socket, nonce <> "\n"),
               {:ok, line} <- :gen_tcp.recv(socket, 0, 1_500),
               ["JER1", id, ^nonce, proof] <- String.split(String.trim_trailing(line, "\n"), " "),
               true <- byte_size(proof) == 64,
               :ok <- :gen_tcp.controlling_process(socket, owner),
               do: GenServer.call(owner, {:attach, socket, id, nonce, proof})

        if result != :ok, do: :gen_tcp.close(socket)
        accept(listener, owner)

      {:error, :closed} ->
        :ok

      _ ->
        exit(:listener_lost)
    end
  end

  @impl true
  def handle_call({:attach, socket, id, nonce, proof}, _, s) do
    with true <- id in s.ids and is_nil(s.socket),
         {:ok, binding, key} <- H.SourceManager.editor_authority(id),
         true <- Plug.Crypto.secure_compare(H.Wire.mac(key, "JER1 #{id} #{nonce}"), proof),
         :ok <- :gen_tcp.send(socket, "OK " <> H.Wire.mac(key, "JER1 OK #{id} #{nonce}") <> "\n"),
         :ok <- :inet.setopts(socket, packet: :raw) do
      Process.send_after(self(), {:expire, socket}, 2_000)
      {:reply, :ok, %{s | socket: %{socket: socket, id: id, binding: binding}}}
    else
      _ -> {:reply, {:error, :denied}, s}
    end
  end

  def handle_call(
        {:take, id},
        {pid, _},
        %{socket: %{socket: socket, id: id, binding: binding}} = s
      ) do
    with {:ok, ^binding, ^pid} <- H.SourceManager.editor_reader(id),
         :ok <- :gen_tcp.controlling_process(socket, pid) do
      {:reply, {:ok, socket}, %{s | socket: nil}}
    else
      _ -> {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:take, _}, _, s), do: {:reply, :empty, s}
  @impl true
  def handle_info({:expire, socket}, %{socket: %{socket: socket}} = s) do
    :gen_tcp.close(socket)
    {:noreply, %{s | socket: nil}}
  end

  def handle_info(_, s), do: {:noreply, s}
end
