defmodule NookDesktop.JarvisHost.RetainedPage do
  @moduledoc "Closed bounded JSON source page. No arbitrary external terms or executable locators."
  alias Jarvis.Contracts.EvidenceIdentity
  alias Jarvis.Contracts.EvidenceIdentity.Gap
  @max_seq 9_223_372_036_854_775_807

  def decode(bytes, {scope, source, stream}, spec)
      when is_binary(bytes) and byte_size(bytes) <= spec.wire do
    with {:ok,
          %{
            "version" => 1,
            "stream" => [^scope, ^source, ^stream],
            "first" => first,
            "last" => last,
            "previous" => previous,
            "following" => following,
            "items" => items
          } = page} <- JSON.decode(bytes),
         true <-
           valid_range?(page, first, last),
         true <- is_list(items) and length(items) in 1..32 and length(items) <= spec.items,
         {:ok, previous} <- cursor(previous),
         {:ok, following} when is_binary(following) <- cursor(following),
         {:ok, rows, width} <- items(items, spec),
         true <- first + width - 1 == last and :erlang.external_size(rows) <= spec.decoded do
      {:ok,
       %{
         first: first,
         last: last,
         previous: previous,
         following: following,
         items: rows,
         length: byte_size(bytes),
         checksum: :erlang.crc32(bytes),
         digest: :crypto.hash(:sha256, bytes)
       }}
    else
      _ -> {:error, :invalid_page}
    end
  rescue
    _ -> {:error, :invalid_page}
  end

  def decode(_, _, _), do: {:error, :invalid_page}

  defp cursor(nil), do: {:ok, nil}

  defp cursor(value) when is_binary(value) and byte_size(value) <= 5464 do
    case Base.decode64(value) do
      {:ok, bytes} when byte_size(bytes) <= 4096 -> {:ok, bytes}
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor(_), do: {:error, :invalid_cursor}

  @doc false
  def items(rows, spec) do
    Enum.reduce_while(rows, {:ok, [], 0}, fn row, {:ok, acc, width} ->
      case item(row, spec) do
        {:ok, value, n} when width + n < @max_seq -> {:cont, {:ok, [value | acc], width + n}}
        _ -> {:halt, {:error, :invalid_item}}
      end
    end)
    |> case do
      {:ok, rows, width} -> {:ok, Enum.reverse(rows), width}
      error -> error
    end
  end

  defp item(%{"gap" => reason, "count" => count, "start_us" => start, "end_us" => stop} = row, _)
       when map_size(row) == 4 and (is_nil(count) or (is_integer(count) and count > 0)) do
    {:ok, struct!(Gap, reason: reason, count: count, start_us: start, end_us: stop), count || 1}
  end

  defp item(
         %{
           "kind" => kind,
           "key" => key,
           "revision" => revision,
           "resource" => resource,
           "representation" => representation,
           "occurred_us" => occurred,
           "time_basis" => basis,
           "uncertainty_us" => uncertainty,
           "origins" => origins,
           "fields" => fields,
           "parts" => parts
         } = row,
         spec
       )
       when map_size(row) == 11 and is_list(origins) and length(origins) in 1..8 and
              is_list(parts) and length(parts) <= 4 do
    if not Jarvis.Core.SourceItem.resource_allowed?(representation, spec.locator, resource) or
         representation != spec.representation,
       do: throw(:invalid_item)

    origins =
      Enum.map(origins, fn
        [domain, first, last, nil, from, until] ->
          [domain, first, last, nil, from, until]

        [domain, first, last, occurrence, from, until] when is_binary(occurrence) ->
          {:ok, <<_::256>> = opaque} = Base.decode64(occurrence)
          [domain, first, last, {:bytes, opaque}, from, until]
      end)

    parts =
      Enum.map(parts, fn
        %{
          "key" => k,
          "media" => media,
          "fidelity" => fidelity,
          "bytes" => encoded,
          "extent" => extent
        } = p
        when map_size(p) == 5 ->
          {:ok, bytes} = Base.decode64(encoded)

          true =
            valid_extent?(extent)

          %{key: k, media: media, fidelity: fidelity, bytes: bytes, extent: extent}
      end)

    {:ok,
     struct!(EvidenceIdentity,
       kind: kind,
       schema: 1,
       upstream_key: key,
       upstream_rev: revision,
       resource: resource,
       representation: representation,
       occurred_us: occurred,
       time_basis: basis,
       uncertainty_us: uncertainty,
       origins: origins,
       fields: fields,
       parts: parts
     ), 1}
  rescue
    _ -> {:error, :invalid_item}
  catch
    _, _ -> {:error, :invalid_item}
  end

  defp item(_, _), do: {:error, :invalid_item}

  defp valid_range?(page, first, last) do
    map_size(page) == 7 and is_integer(first) and is_integer(last) and first > 0 and
      last >= first and last < @max_seq
  end

  defp valid_extent?(extent) do
    is_nil(extent) or
      match?(
        [lo, hi] when is_integer(lo) and is_integer(hi) and lo >= 0 and hi > lo,
        extent
      )
  end
end
