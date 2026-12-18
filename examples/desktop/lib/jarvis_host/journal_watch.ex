defmodule NookDesktop.JarvisHost.JournalWatch do
  @moduledoc "Read an enrolled Watchexec unit's native journal through a bounded libsystemd port. No host spool."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation
  @prefix "journal:"
  @max_response 262_144
  def max_bytes, do: @max_response

  def open(%{"kind" => "ubuntu-files", "id" => id, "target" => target} = selection, cursor) do
    with true <- H.WorkstationTarget.valid?("ubuntu-files", target),
         true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, id),
         exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe"),
         true <- File.regular?(exe) do
      args = ["--distribution", target["distribution"], "--exec", "/usr/local/lib/jarvis-native-process/journal-reader", id]
      position = case cursor.checkpoint do
        @prefix <> value -> value
        _ -> "-"
      end
      # The source worker owns this port for the lifetime of its lease. The
      # reader waits for a cursor request; no journal batch is read on open.
      port = Port.open({:spawn_executable, String.to_charlist(exe)},
        [:binary, :exit_status, :use_stdio, :hide, {:packet, 4},
         args: Enum.map(args, &String.to_charlist/1)])
      {:ok, %{port: port, selection: selection, position: position, initial: position == "-"}}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def next(%{port: port} = state, limit) do
    true = Port.command(port, state.position)

    receive do
      {^port, {:data, bytes}} when byte_size(bytes) <= @max_response ->
        decode(bytes, state, limit)
      {^port, {:data, _}} -> {:error, :unavailable}
      {^port, {:exit_status, _}} -> {:error, :unavailable}
    after
      1_500 -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def decode(<<status, ?\n, body::binary>>, state, limit) when status in [?O, ?G] and limit in 2..32 do
    rows = String.split(body, "\n", trim: true)
    gap = if rows != [] and (state.initial or status == ?G), do: [%{"gap" => if(status == ?G, do: "overflow", else: "source_restart")}], else: []
    {events, position} = Enum.reduce_while(rows, {gap, state.position}, fn row, {acc, prior} ->
      case String.split(row, "\t", parts: 3) do
        [cursor, time, message] ->
          with true <- cursor?(cursor),
               {us, ""} when us >= 0 and us < 9_223_372_036_854_775_807 <- Integer.parse(time) do
            batch = case JSON.decode(message) do
              {:ok, value} -> H.Watchexec.normalize(value, state.selection, state.selection["binding"])
              _ -> [%{"gap" => "incomplete"}]
            end
            # The native cursor is the checkpoint only after the complete row
            # fits. An oversized single observation is represented as a gap.
            batch = if length(batch) > limit - 1, do: [%{"gap" => "overflow"}], else: batch
            if length(acc) + length(batch) > limit do
              {:halt, {acc, prior}}
            else
              events = Enum.map(batch, &native_identity(&1, cursor, us))
              {:cont, {acc ++ events, cursor}}
            end
          else
            _ -> throw(:invalid_journal)
          end
        _ -> throw(:invalid_journal)
      end
    end)
    next = %{state | position: position, initial: state.initial and rows == []}
    if events == [], do: {:idle, next}, else: {:ok, events, @prefix <> position, next}
  rescue
    _ -> {:error, :unavailable}
  catch
    :invalid_journal -> {:error, :unavailable}
  end

  def decode(_, _, _), do: {:error, :unavailable}

  defp cursor?(value), do: byte_size(value) in 1..2048 and Regex.match?(~r/\A[!-~]+\z/, value)

  defp native_identity(%{"gap" => _} = event, _, _), do: event
  defp native_identity(event, cursor, time) do
    id = Workstation.digest(JSON.encode!([cursor, event["fields"]["operation"], event["fields"]["path"]])) |> binary_part(0, 32)
    %{event | "id" => id, "occurred_us" => time}
  end
end
