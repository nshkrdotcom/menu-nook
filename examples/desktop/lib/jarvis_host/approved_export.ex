defmodule NookDesktop.JarvisHost.ApprovedExport do
  @moduledoc "Explicit immutable local exports, admitted through the same retained page contract."
  alias NookDesktop.JarvisHost, as: H

  @kinds %{
    "activitywatch" => {"activitywatch.event", "activitywatch.event"},
    "bookmark" => {"bookmark.record", "bookmark.record"},
    "runner" => {"runner.report", "runner.case"},
    "archive" => {"archive.text", "archive.import"}
  }

  def enrollment(config, exports) when is_list(exports) and length(exports) <= 16 do
    Enum.reduce(exports, {[], %{}, %{}}, fn selection, {ds, gs, ss} ->
      %{"id" => id, "adapter" => adapter, "digest" => digest} = selection
      true = map_size(selection) == 3 and id?(id) and digest?(digest)
      {rep, kind} = Map.fetch!(@kinds, adapter)
      key = {"desktop", id, "export"}
      false = Map.has_key?(gs, key)
      purposes = ~w(capture retain owner_display extract index answer)
      d = H.JournalProfile.descriptor(key, adapter, id, rep, purposes)

      spec = %{
        scope: "desktop",
        locator: id,
        representation: rep,
        wire: 65_536,
        decoded: 131_072,
        items: 8
      }

      source = %{
        adapter: __MODULE__,
        config: Map.take(config, [:dir, :helper]),
        id: id,
        digest: digest,
        adapter_kind: adapter,
        kind: kind,
        representation: rep
      }

      {ds ++ [d],
       Map.put(gs, key, %{
         capture: spec,
         retain: true,
         owner_display: true,
         extract: true,
         answer: true
       }), Map.put(ss, key, source)}
    end)
  end

  def init(%{id: id} = config, {"desktop", id, "export"} = key, _cursor),
    do: {:ok, Map.put(config, :key, key)}

  # Only bounded metadata survives a reservation. Never retain decoded private
  # export contents in the worker while it does not hold intake credit.
  def next(%{verified_count: count} = state, %{next_seq: next} = cursor, _spec)
      when next == count + 1 do
    if valid_cursor?(state, cursor, count), do: :exhausted, else: {:error, :invalid_export}
  end

  def next(state, cursor, spec) do
    with {:ok, bytes} <-
           H.PrivateFiles.read(state.config, state.config.dir, "export-" <> state.id),
         true <- hash(bytes) == state.digest,
         {:ok, records} <- H.ExportRecords.decode(state.adapter_kind, bytes),
         true <- length(records) <= 256,
         true <- valid_cursor?(state, cursor, length(records)) do
      offset = cursor.next_seq - 1

      case Enum.slice(records, offset, spec.items) do
        [] ->
          :exhausted

        rows ->
          export_page(state, cursor, rows, spec, records)
      end
    else
      _ -> {:error, :invalid_export}
    end
  rescue
    _ -> {:error, :invalid_export}
  end

  defp valid_cursor?(_, %{next_seq: 1, checkpoint: nil}, _), do: true

  defp valid_cursor?(s, %{next_seq: next, checkpoint: checkpoint}, count),
    do: is_integer(next) and next >= 2 and next <= count + 1 and checkpoint == cursor(s, next - 1)

  defp build(s, cursor, rows, spec) do
    items = Enum.map(rows, &item(s, &1))
    page(s, cursor, items, spec)
  end

  defp page(s, c, items, spec) do
    last = c.next_seq + length(items) - 1

    data =
      JSON.encode!(%{
        "version" => 1,
        "stream" => Tuple.to_list(s.key),
        "first" => c.next_seq,
        "last" => last,
        "previous" => if(c.checkpoint, do: Base.encode64(c.checkpoint)),
        "following" => Base.encode64(cursor(s, last)),
        "items" => items
      })

    cond do
      byte_size(data) <= spec.wire -> {:ok, data}
      length(items) > 1 -> page(s, c, Enum.drop(items, -1), spec)
      true -> {:error, :invalid_export}
    end
  end

  defp item(s, row) do
    time = row.time

    %{
      "kind" => s.kind,
      "key" => row.key,
      "revision" => row.revision,
      "resource" => Jarvis.Core.SourceItem.resource_id(s.id, row.resource),
      "representation" => s.representation,
      "occurred_us" => time,
      "time_basis" => if(time, do: "source_utc", else: "unknown"),
      "uncertainty_us" => nil,
      "origins" => row.origins,
      "fields" => row.fields,
      "parts" => row.parts
    }
  end

  def ack(s, _page), do: {:ok, s}
  defp cursor(s, offset), do: s.digest <> ":" <> Integer.to_string(offset)
  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp id?(s), do: is_binary(s) and Regex.match?(~r/\A[0-9a-f]{32}\z/, s)
  defp digest?(s), do: is_binary(s) and Regex.match?(~r/\A[0-9a-f]{64}\z/, s)

  defp export_page(state, cursor, rows, spec, records) do
    case build(state, cursor, rows, spec) do
      {:ok, page} -> {:ok, page, Map.put(state, :verified_count, length(records))}
      other -> other
    end
  end
end
