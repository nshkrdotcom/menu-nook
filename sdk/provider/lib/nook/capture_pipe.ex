defmodule Nook.CapturePipe do
  @moduledoc """
  Optional local Windows Named Pipe consumer for Menu Nook's in-memory capture stream.
  Connects to `\\\\.\\pipe\\menu-nook-capture` (owner-only DACL, local-only) and delivers
  decoded `capture_batch` maps to `handler.handle_capture/1`.
  """
  use GenServer
  @default_pipe ~c"\\\\.\\pipe\\menu-nook-capture"
  @frame_marker ~s({"bytes":)
  @max_frame 16_384

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  def connected?(server), do: GenServer.call(server, :connected?)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    handler = Keyword.fetch!(opts, :handler)
    pipe = Keyword.get(opts, :pipe, @default_pipe)
    state = %{handler: handler, pipe: pipe, reader: nil, connected?: false}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    {:noreply, spawn_reader(state)}
  end

  @impl true
  def handle_call(:connected?, _from, state), do: {:reply, state.connected?, state}

  @impl true
  def handle_info({:pipe_connected, pid}, %{reader: pid} = state) do
    {:noreply, %{state | connected?: true}}
  end

  def handle_info({:EXIT, pid, _reason}, %{reader: pid} = state) do
    Process.send_after(self(), :reconnect, 1_500)
    {:noreply, %{state | reader: nil, connected?: false}}
  end

  def handle_info(:reconnect, %{reader: nil} = state) do
    {:noreply, spawn_reader(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{reader: pid}) when is_pid(pid) do
    Process.exit(pid, :shutdown)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp spawn_reader(%{handler: handler, pipe: pipe} = state) do
    parent = self()

    reader =
      spawn_link(fn ->
        case :file.open(pipe, [:read, :raw, :binary]) do
          {:ok, fd} ->
            send(parent, {:pipe_connected, self()})

            try do
              read_stream(fd, handler)
            after
              :file.close(fd)
            end

          {:error, _reason} ->
            :ok
        end
      end)

    %{state | reader: reader}
  end

  defp read_stream(fd, handler) do
    case :file.read(fd, byte_size(@frame_marker)) do
      {:ok, @frame_marker} -> read_frame(fd, handler)
      {:ok, prefix} when prefix != "" -> read_legacy(fd, prefix, handler)
      result -> result
    end
  end

  # A raw Windows pipe read can wait for every requested byte. Reading the
  # advertised length delivers short batches even when the desktop goes idle.
  defp read_frame(fd, handler) do
    with {:ok, <<"\"", digits::binary-size(5), "\",">>} <- :file.read(fd, 8),
         {size, ""} when size > 0 and size <= @max_frame <- Integer.parse(digits),
         {:ok, payload} when byte_size(payload) == size <- :file.read(fd, size),
         true <- :binary.last(payload) == ?\n do
      dispatch_line("{" <> payload, handler)

      case :file.read(fd, byte_size(@frame_marker)) do
        {:ok, @frame_marker} -> read_frame(fd, handler)
        result -> result
      end
    else
      _ -> {:error, :invalid_frame}
    end
  end

  defp read_legacy(fd, acc, handler) do
    case :file.read(fd, 8_192) do
      {:ok, chunk} when chunk != "" ->
        acc = process_lines(acc <> chunk, handler)
        read_legacy(fd, acc, handler)

      eof when eof in [:eof, {:ok, ""}] ->
        :eof

      {:error, reason} ->
        reason
    end
  end

  defp process_lines(data, handler) do
    case :binary.split(data, "\n") do
      [line, rest] ->
        dispatch_line(line, handler)
        process_lines(rest, handler)

      [incomplete] ->
        incomplete
    end
  end

  defp dispatch_line("", _handler), do: :ok

  defp dispatch_line(line, handler) do
    case JSON.decode(line) do
      {:ok, %{"type" => "capture_batch"} = batch} ->
        if function_exported?(handler, :handle_capture, 1) do
          try do
            handler.handle_capture(batch)
          rescue
            _ -> :ok
          end
        end

      _ ->
        :ok
    end
  end
end
