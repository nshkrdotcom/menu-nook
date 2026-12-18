defmodule NookDesktop.JarvisHost.WorkstationPage do
  @moduledoc "Convert a bounded batch of normalized upstream observations to Journal admission."
  alias Jarvis.Contracts.EvidenceIdentity
  alias Jarvis.Contracts.EvidenceIdentity.Gap
  alias Jarvis.Core.{SourceItem, Workstation}

  # Host calls only after SourceWorker redeemed credit. No filesystem paths,
  # command execution or authority selection are derived from an event body.

  @doc "Prepare a local batch without serializing a retained wire page."
  def build(key, spec, cursor, events, basis)
      when is_list(events) and length(events) in 1..32 and basis in ~w(observed_by_host source_utc) do
    with %{generation: _, next_seq: seq, checkpoint: previous} <- cursor,
         true <- is_integer(seq) and seq > 0 and length(events) <= spec.items,
         {:ok, items} <- items(spec, seq, events, basis),
         width = length(items),
         true <- seq + width - 1 < 9_223_372_036_854_775_807,
         true <- :erlang.external_size(items) <= spec.decoded,
         true <- Enum.all?(items, &valid_item?(&1, spec)),
         following = :crypto.hash(:sha256, :erlang.term_to_binary({key, seq, items}, [:deterministic])) do
      {:ok, %{first: seq, last: seq + width - 1, previous: previous, following: following, items: items}}
    else
      _ -> {:error, :invalid_page}
    end
  rescue
    _ -> {:error, :invalid_page}
  end

  def build(_, _, _, _, _), do: {:error, :invalid_page}

  defp items(spec, seq, events, basis) do
    events
    |> Enum.with_index(seq)
    |> Enum.reduce_while({:ok, []}, fn {event, pos}, {:ok, acc} ->
      case item(spec, pos, event, basis) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp item(_, _, %{"gap" => reason} = event, _)
       when map_size(event) == 1 and
              reason in ~w(overflow source_restart unavailable withheld paused locked suspended unattributed incomplete checkpoint),
       do: {:ok, %Gap{reason: reason, count: nil, start_us: nil, end_us: nil}}

  defp item(
         %{representation: rep, locator: locator},
         seq,
         %{"id" => id, "occurred_us" => time, "fields" => fields, "text" => text} = event,
         basis
       )
       when map_size(event) == 4 and is_binary(id) and time in 0..9_223_372_036_854_775_807 and
              is_map(fields) do
    if valid_id?(rep, id, basis) and Workstation.representation?(rep) and
         fields["binding"] == locator and
         valid_text?(text) do
      resource = Workstation.resource_id(locator, fields)
      true = SourceItem.resource_allowed?(rep, locator, resource)
      parts = if is_nil(text), do: [], else: [
        %{key: "text", media: "text/plain", fidelity: "source_text", bytes: text, extent: nil}
      ]
      {:ok, %EvidenceIdentity{
        kind: rep, schema: 1, upstream_key: id, upstream_rev: "1",
        resource: resource, representation: rep, occurred_us: time, time_basis: basis,
        uncertainty_us: if(basis == "source_utc", do: nil, else: 1_000_000),
        origins: origins(rep, fields, seq, id, time), fields: fields, parts: parts
      }}
    else
      {:error, :invalid_event}
    end
  end

  defp item(_, _, _, _), do: {:error, :invalid_event}

  defp valid_id?("process.events", id, "source_utc"), do: Regex.match?(~r/\A[0-9a-f]{64}\z/, id)
  defp valid_id?("process.events", _, _), do: false
  defp valid_id?(_, id, _), do: Regex.match?(~r/\A[0-9a-f]{32}\z/, id)

  defp origins("process.events", fields, _, id, time),
    do: [[fields["session"], 0, 0, {:bytes, Base.decode16!(id, case: :lower)}, time, time + 1]]

  defp origins(_, fields, seq, _, time), do: [[fields["session"], seq, seq, nil, time, time + 1]]

  defp valid_text?(text), do: is_nil(text) or (is_binary(text) and byte_size(text) <= 16_384)

  defp valid_item?(%Jarvis.Contracts.EvidenceIdentity.Gap{}, _), do: true

  defp valid_item?(item, spec),
    do: SourceItem.valid?(item, Map.put(spec, :adapter, "workstation"))
end
