defmodule NookDesktop.JarvisHost.WorkstationPage do
  @moduledoc "Convert a bounded batch of normalized upstream observations to Journal admission."
  alias Jarvis.Contracts.EvidenceIdentity
  alias Jarvis.Contracts.EvidenceIdentity.{Gap, Checkpoint}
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

  @doc "Check an external process original before adding it to a batch."
  def validate_process_event(locator, %{"fields" => %{"binding" => binding}} = event)
      when binding == locator do
    spec = %{representation: "process.events", locator: locator}

    with {:ok, item} <- item(spec, 0, event, "source_utc"),
         true <- valid_item?(item, spec) do
      :ok
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  # The binding is trusted host metadata, never external evidence.
  def validate_process_event(_, _), do: {:error, :invalid_event}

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

  defp item(%{representation: "filesystem.events"}, _, %{"checkpoint" => true} = event, "source_utc")
       when map_size(event) == 1, do: {:ok, %Checkpoint{}}

  defp item(_, _, %{"gap" => reason} = event, _)
       when map_size(event) == 1 and
              reason in ~w(overflow source_restart unavailable withheld paused locked suspended unattributed incomplete),
       do: {:ok, %Gap{reason: reason, count: nil, start_us: nil, end_us: nil}}

  defp item(
         %{representation: rep, locator: locator},
         seq,
         %{"id" => id, "occurred_us" => time, "fields" => fields} = event,
         basis
       )
       when map_size(event) == 3 and is_binary(id) and time in 0..9_223_372_036_854_775_807 and
              is_map(fields) do
    if valid_id?(rep, id, basis) and Workstation.representation?(rep) and
         fields["binding"] == locator do
      resource = Workstation.resource_id(locator, fields)
      true = SourceItem.resource_allowed?(rep, locator, resource)
      {:ok, %EvidenceIdentity{
        kind: rep, schema: 2, upstream_key: id, upstream_rev: "1",
        resource: resource, representation: rep, occurred_us: time, time_basis: basis,
        uncertainty_us: if(basis == "source_utc", do: nil, else: 1_000_000),
        origins: origins(rep, fields, seq, id, time), fields: fields, parts: []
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

  defp origins("filesystem.events", fields, _, id, time) do
    occurrence = :crypto.hash(:sha256, Base.decode16!(id, case: :lower))
    [[fields["session"], 0, 0, {:bytes, occurrence}, time, time + 1]]
  end

  defp valid_item?(%Gap{}, _), do: true
  defp valid_item?(%Checkpoint{}, _), do: true

  defp valid_item?(item, spec),
    do: SourceItem.valid?(item, spec)
end
