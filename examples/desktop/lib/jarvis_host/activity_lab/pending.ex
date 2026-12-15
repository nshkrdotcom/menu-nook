defmodule NookDesktop.JarvisHost.ActivityLab.Pending do
  @moduledoc "Pure, conservative coalescing of adjacent unissued evidence packets."
  alias Jarvis.Core.ActivityLab, as: Core

  def same_coverage?(interval, coverage), do: interval.coverage == coverage

  # Evidence value, not inferred user intent. Do not favor an origin: a
  # measured button/scroll transition and a fictional edit both outrank
  # a cursor-motion fragment. Classification never changes the packet.
  def evidence_class(packet) do
    rows = packet_rows(packet)

    cond do
      Enum.any?(rows, &transition?/1) -> :transition
      Enum.any?(rows, &interaction?/1) -> :interaction
      true -> :motion
    end
  end

  defp transition?(%{kind: kind}) when kind in [:edit, :composition, :submit, :cancel, :response],
    do: true

  defp transition?(%{origin: :measured, kind: :mouse} = row),
    do: row[:buttons] not in [nil, 0] or row[:wheel] not in [nil, 0]

  defp transition?(_), do: false

  defp interaction?(%{kind: kind}) when kind in [:key, :navigation, :interruption, :resume],
    do: true

  defp interaction?(%{kind: :mouse} = row), do: not Core.movement?(row)
  defp interaction?(_), do: false

  defp rank(:motion), do: 0
  defp rank(:interaction), do: 1
  defp rank(:transition), do: 2

  # Keep the two strongest pending packets. Within a class retain freshness;
  # dispatch still follows the existing FIFO order of the survivors.
  def evict(pending) do
    origins = Enum.frequencies_by(pending, &Map.get(&1, :origin))

    dropped = Enum.min_by(pending, fn interval ->
      # Preserve both sources when evidence rank and terminal value are equal.
      # This does not put motion ahead of a terminal operation.
      {rank(interval.evidence_class), terminal_weight(interval.packet),
       -Map.fetch!(origins, Map.get(interval, :origin)), interval.sealed_at}
    end)
    index = Enum.find_index(pending, &(&1.id == dropped.id))

    # An omitted range fences earlier survivors of that source only. A later
    # survivor can still merge with subsequent adjacent evidence, and dropping
    # measured work must not make independent fictional evidence unmergeable.
    kept =
      pending
      |> Enum.with_index()
      |> Enum.reject(fn {interval, _} -> interval.id == dropped.id end)
      |> Enum.map(fn {interval, i} ->
        if i < index and Map.get(interval, :origin) == Map.get(dropped, :origin),
          do: %{interval | mergeable: false},
          else: interval
      end)

    {dropped, kept}
  end

  # A terminal observation is rarer and more useful for resolving an outcome
  # than another edit fragment. Do not infer success from the priority itself.
  defp terminal_weight(packet) do
    rows = packet_rows(packet)

    cond do
      Core.complete_operation?(packet) -> 2
      Enum.any?(rows, &(&1.kind in [:submit, :response, :cancel])) -> 1
      true -> 0
    end
  end

  # A measured focus/intentional exclusion is not a fictional source fence.
  # Unknown measured loss/clock changes stay conservative across both lanes.
  def boundary_origins(%{origin: :measured, kind: :gap, reason: "excluded_context"}),
    do: [:measured]

  def boundary_origins(%{origin: :measured, kind: kind})
      when kind in [:gap, :clock, :baseline_partial],
      do: [:measured, :simulated]

  def boundary_origins(%{origin: origin}), do: [origin]

  def coverage_boundary?(row), do: row.kind in [:gap, :clock, :baseline_begin, :baseline_partial]

  def material_count(packet), do: Enum.count(packet_rows(packet), &Core.material?/1)

  # Cursor motion remains in the committed recorder and private timeline.
  # Without an observed interaction there is no useful task inference to buy.
  # Do not suppress absolute/invalid reports or any button/wheel transition.
  def motion_context_only?(rows) do
    material = Enum.filter(rows, &Core.material?/1)

    material != [] and Enum.all?(material, fn row ->
      row.origin == :measured and (row.kind == :movement or Core.movement?(row))
    end)
  end

  # Exact material ranges, not a min/max envelope containing earlier window
  # context or nonselected source rows. One omission per consecutive run.
  def material_ranges(packet, reason), do: material_row_ranges(packet_rows(packet), reason)

  def material_row_ranges(rows, reason) do
    rows
    |> Enum.filter(&Core.material?/1)
    |> Enum.group_by(&{&1.origin, &1.recording})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {_, rows} ->
      rows
      |> Enum.sort_by(& &1.seq)
      |> Enum.reduce([], &append_range(Core.range(&1, reason), &2))
      |> Enum.reverse()
    end)
  end

  defp append_range(row, [last | rest]) when last.last_seq + 1 == row.first_seq do
    [%{last | last_seq: row.last_seq, first_us: min(last.first_us, row.first_us),
              last_us: max(last.last_us, row.last_us)} | rest]
  end

  defp append_range(row, ranges), do: [row | ranges]

  def boundary_reason(%{kind: :gap, reason: "excluded_context"}), do: :excluded_context
  def boundary_reason(%{kind: :gap}), do: :coverage_gap
  def boundary_reason(row), do: row.kind

  # The caller supplies consecutive pending intervals from one active run.
  # No resetting the older deadline, moving an issued ID, or dropping rows.
  def merge(left, right) do
    with true <- compatible?(left, right),
         {:ok, rows} <- unique_rows(packet_rows(left.packet) ++ packet_rows(right.packet)),
         true <- disjoint?(rows) and bounded_span?(rows),
         {[packet], []} <- Core.packets(rows, left.packet.prior),
         true <- Core.valid_packet?(packet) do
      {:ok, packet}
    else
      _ -> :separate
    end
  end

  defp compatible?(left, right) do
    left.mergeable and right.mergeable and is_nil(left.issued_at) and is_nil(right.issued_at) and
      Map.get(left, :origin) == Map.get(right, :origin) and
      left.boundary == right.boundary and same_coverage?(left, right.coverage) and
      left.expectation == right.expectation and left.packet.prior == right.packet.prior and
      not Enum.any?(packet_rows(left.packet) ++ packet_rows(right.packet), &barrier?/1)
  end

  defp barrier?(row), do: row.kind in [:gap, :clock, :baseline_partial]
  defp packet_rows(packet), do: Enum.map(packet.order, &Map.fetch!(packet.rows, &1))
  defp key(row), do: {row.origin, row.recording, row.seq}

  # A repeated earlier context row may be included in both original packets.
  # Only identical nonmaterial window context can be deduplicated; conflicting
  # values and repeated material observations refuse coalescing.
  defp unique_rows(rows) do
    rows
    |> Enum.group_by(&key/1)
    |> Map.values()
    |> Enum.reduce_while({:ok, []}, &collect_group/2)
  end

  defp collect_group([row], {:ok, acc}), do: {:cont, {:ok, [row | acc]}}

  defp collect_group([row | _] = group, {:ok, acc}) do
    if row.kind in [:window, :focus, :baseline_window] and Enum.all?(group, &(&1 == row)),
      do: {:cont, {:ok, [row | acc]}},
      else: {:halt, :separate}
  end

  defp disjoint?(rows) do
    rows
    |> Enum.group_by(&{&1.origin, &1.recording})
    |> Map.values()
    |> Enum.all?(&ordered_ranges?/1)
  end

  defp bounded_span?(rows) do
    first = Enum.min_by(rows, & &1.utc_us).utc_us
    last = rows |> Enum.map(&(Map.get(&1, :last_us) || &1.utc_us)) |> Enum.max()
    last - first <= Core.context_us()
  end

  defp ordered_ranges?(rows) do
    rows
    |> Enum.sort_by(& &1.seq)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [left, right] -> Map.get(left, :last_seq, left.seq) < right.seq end)
  end
end
