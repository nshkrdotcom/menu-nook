defmodule NookDesktop.JarvisHost.ActivityLab.Pending do
  @moduledoc "Pure, conservative coalescing of adjacent unissued evidence packets."
  alias Jarvis.Core.ActivityLab, as: Core

  def same_coverage?(interval, coverage), do: interval.coverage == coverage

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
