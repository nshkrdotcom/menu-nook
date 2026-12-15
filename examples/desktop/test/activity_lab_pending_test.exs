if Mix.target() == :host do
  defmodule NookDesktop.ActivityLabPendingTest do
    use ExUnit.Case, async: true
    alias Jarvis.Core.ActivityLab, as: Core
    alias NookDesktop.JarvisHost.ActivityLab.Pending

    defp row(seq, attrs \\ %{}) do
      Map.merge(
        %{
          origin: :simulated,
          recording: "fictional",
          seq: seq,
          last_seq: seq,
          mono_us: seq * 1000,
          utc_us: seq * 1000,
          kind: :edit,
          subject: 1,
          text: "fictional edit"
        },
        attrs
      )
    end

    defp interval(rows, attrs \\ %{}) do
      {[packet], []} = Core.packets(rows)

      Map.merge(
        %{
          packet: packet,
          mergeable: true,
          boundary: 1,
          coverage: 1,
          issued_at: nil,
          expectation: nil
        },
        attrs
      )
    end

    test "adjacent unissued intervals preserve original rows and exact order" do
      left = interval([row(1), row(2)])
      right = interval([row(3), row(4)])
      assert {:ok, packet} = Pending.merge(left, right)
      assert Core.valid_packet?(packet)
      assert Enum.map(packet.order, &packet.rows[&1].seq) == [1, 2, 3, 4]
      assert Enum.map(packet.order, &packet.rows[&1]) == Enum.map(1..4, &row/1)
    end

    test "boundary, coverage, issued, omitted and scenario changes refuse merging" do
      left = interval([row(1)])
      right = interval([row(2)])

      for change <- [
            %{boundary: 2},
            %{coverage: 2},
            %{issued_at: 100},
            %{mergeable: false},
            %{expectation: %{story: 2}}
          ] do
        assert :separate = Pending.merge(left, Map.merge(right, change))
      end

      {[different_prior], []} = Core.packets([row(2)], %{claims: []})
      assert :separate = Pending.merge(left, %{right | packet: different_prior})
      assert Pending.same_coverage?(left, 1)
      refute Pending.same_coverage?(left, 2)
    end

    test "an exact earlier context row is shared, but conflicting rows or overlaps refuse" do
      context = row(1, %{origin: :measured, recording: "real", kind: :window, title: "fixture"})
      left = interval([context, row(2)])
      right = interval([context, row(3)])
      assert {:ok, packet} = Pending.merge(left, right)
      assert length(packet.order) == 3
      assert :separate = Pending.merge(left, interval([%{context | title: "other"}, row(3)]))
      assert :separate = Pending.merge(left, interval([row(2)]))
      assert :separate = Pending.merge(interval([row(1, %{last_seq: 2})]), interval([row(2)]))
    end

    test "only fictional material stays open across a known measured exclusion" do
      gap = row(2, %{origin: :measured, recording: "real", kind: :gap, reason: "excluded_context"})
      context = row(1, %{origin: :measured, recording: "real", kind: :window})
      edit = row(1)
      assert Pending.carry_exclusion?([edit, context], gap)
      assert Pending.exclusion_rows([edit, context, gap]) == [edit, gap]
      refute Pending.carry_exclusion?([edit, %{context | kind: :mouse}], gap)
      refute Pending.carry_exclusion?([edit], %{gap | reason: "queue_loss"})
      refute Pending.carry_exclusion?([edit], %{gap | origin: :simulated})
      refute Pending.carry_exclusion?([context], gap)
      unknown = %{gap | reason: "queue_loss"}
      refute Pending.carry_exclusion?([edit, unknown], gap)
      assert Pending.exclusion_rows([unknown, edit, gap]) == [unknown, edit, gap]
    end

    test "omitted material ranges never span unrelated earlier context or holes" do
      context = row(1, %{origin: :measured, recording: "real", kind: :window})
      interval = interval([context, row(3), row(4), row(8)])
      ranges = Pending.material_ranges(interval.packet, :queue_evicted)
      assert Enum.map(ranges, &{&1.origin, &1.first_seq, &1.last_seq}) ==
               [{:simulated, 3, 4}, {:simulated, 8, 8}]
    end

    test "packet budget and coverage barriers cannot be bypassed" do
      left = interval([row(1, %{text: String.duplicate("a", 13_000)})])
      right = interval([row(2, %{text: String.duplicate("b", 13_000)})])
      assert :separate = Pending.merge(left, right)
      gap = row(2, %{kind: :gap, reason: "excluded_context"})
      assert :separate = Pending.merge(interval([row(1)]), interval([gap, row(3)]))
      assert :excluded_context = Pending.boundary_reason(gap)
      assert :coverage_gap = Pending.boundary_reason(%{gap | reason: "queue_loss"})
      assert :focus = Pending.boundary_reason(%{kind: :focus})
    end
  end
end
