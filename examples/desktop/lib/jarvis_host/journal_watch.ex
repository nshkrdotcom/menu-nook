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
      {invocation, position} = case cursor.checkpoint do
        nil -> {"-", "-"}
        @prefix <> value ->
          [invocation, position] = String.split(value, ":", parts: 2)
          true = invocation?(invocation) and cursor?(position)
          {invocation, position}
      end
      # The source worker owns this port for the lifetime of its lease. The
      # reader waits for a cursor request; no journal batch is read on open.
      port = Port.open({:spawn_executable, String.to_charlist(exe)},
        [:binary, :exit_status, :use_stdio, :hide, {:packet, 4},
         args: Enum.map(args, &String.to_charlist/1)])
      {:ok, %{port: port, selection: selection, position: position, invocation: invocation}}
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
    gap = if status == ?G, do: [%{"gap" => "overflow"}], else: []
    {events, position, invocation} = Enum.reduce_while(rows, {gap, state.position, state.invocation}, fn row, {acc, prior, previous_run} ->
      case String.split(row, "\t", parts: 6) do
        [cursor, time, sequence_id, sequence, run, message] ->
          with true <- cursor?(cursor) and invocation?(run) and hex_id?(sequence_id),
               {us, ""} when us >= 0 and us < 9_223_372_036_854_775_807 <- Integer.parse(time),
               {number, ""} when number > 0 <- Integer.parse(sequence) do
            batch = case {run, JSON.decode(message)} do
              {"-", _} -> [%{"gap" => "incomplete"}]
              {_, {:ok, value}} -> H.Watchexec.normalize(value, state.selection, run)
              _ -> [%{"gap" => "incomplete"}]
            end
            # The sequence ID/number, not the opaque cursor or delivery sequence,
            # identifies a native entry. A changed invocation is a producer boundary.
            boundary = run != "-" and run != previous_run and not (status == ?G and prior == state.position)
            batch = if length(batch) > limit - 1, do: [%{"gap" => "overflow"}], else: batch
            batch = if boundary, do: [%{"gap" => "source_restart"} | batch], else: batch
            if length(acc) + length(batch) > limit do
              {:halt, {acc, prior, previous_run}}
            else
              events = Enum.map(batch, &native_identity(&1, sequence_id, number, us))
              {:cont, {acc ++ events, cursor, run}}
            end
          else
            _ -> throw(:invalid_journal)
          end
        _ -> throw(:invalid_journal)
      end
    end)
    {position, invocation} = if status == ?G and rows == [], do: {"-", "-"}, else: {position, invocation}
    next = %{state | position: position, invocation: invocation}
    following = @prefix <> invocation <> ":" <> position
    cond do
      events != [] -> {:ok, events, following, next}
      next != state -> {:ok, [%{"checkpoint" => true}], following, next}
      true -> {:idle, next}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :invalid_journal -> {:error, :unavailable}
  end

  def decode(_, _, _), do: {:error, :unavailable}

  defp cursor?(value), do: byte_size(value) in 1..2048 and Regex.match?(~r/\A[!-~]+\z/, value)

  defp hex_id?(value), do: Regex.match?(~r/\A[0-9a-f]{32}\z/, value)
  defp invocation?(value), do: value == "-" or hex_id?(value)

  defp native_identity(%{"gap" => _} = event, _, _, _), do: event
  defp native_identity(event, sequence_id, sequence, time) do
    id = Workstation.digest(JSON.encode!([sequence_id, sequence, event["fields"]["operation"], event["fields"]["path"]])) |> binary_part(0, 32)
    %{event | "id" => id, "occurred_us" => time}
  end
end
