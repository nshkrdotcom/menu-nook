defmodule Nook.CapturePipe do
  @moduledoc """
  Optional local Windows Named Pipe consumer for Menu Nook's in-memory capture stream.
  Connects to `\\\\.\\pipe\\menu-nook-capture` (owner-only DACL, local-only) and delivers
  decoded `capture_batch` maps to `handler.handle_capture/1`.
  """
  use GenServer
  require Logger

  @default_pipe ~c"\\\\.\\pipe\\menu-nook-capture"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    handler = Keyword.fetch!(opts, :handler)
    pipe = Keyword.get(opts, :pipe, @default_pipe)
    state = %{handler: handler, pipe: pipe, reader: nil}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    {:noreply, spawn_reader(state)}
  end

  @impl true
  def handle_info({:reader_exit, _reason}, state) do
    Process.send_after(self(), :reconnect, 1_500)
    {:noreply, %{state | reader: nil}}
  end

  def handle_info(:reconnect, %{reader: nil} = state) do
    {:noreply, spawn_reader(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp spawn_reader(%{handler: handler, pipe: pipe} = state) do
    parent = self()

    pid =
      spawn(fn ->
        reason =
          case :file.open(pipe, [:read, :raw, :binary]) do
            {:ok, fd} ->
              try do
                read_loop(fd, "", handler)
              after
                :file.close(fd)
              end

            {:error, err} ->
              err
          end

        send(parent, {:reader_exit, reason})
      end)

    %{state | reader: pid}
  end

  defp read_loop(fd, acc, handler) do
    case :file.read(fd, 8_192) do
      {:ok, chunk} ->
        acc = process_lines(acc <> chunk, handler)
        read_loop(fd, acc, handler)

      :eof ->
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
