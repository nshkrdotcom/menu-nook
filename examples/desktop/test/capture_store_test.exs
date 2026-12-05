defmodule NookDesktop.CaptureStoreTest do
  use ExUnit.Case, async: false

  alias NookDesktop.CaptureStore

  setup do
    start_supervised!({Phoenix.PubSub, name: NookDesktop.PubSub})
    start_supervised!(CaptureStore)
    Phoenix.PubSub.subscribe(NookDesktop.PubSub, "capture:live")
    :ok
  end

  test "bounds the buffer, counts all events, and broadcasts normalized rows" do
    events =
      for seq <- 1..2_001 do
        %{"seq" => seq, "ts" => 123, "t" => "KEY", "f" => 1, "a" => 65, "app" => "Demo.exe"}
      end

    CaptureStore.ingest(events)

    assert_receive {:capture_batch, [%{key: "A", direction: "up"} | _], %{total: 2_001}}
    {rows, stats} = CaptureStore.snapshot()
    assert length(rows) == 2_000
    assert hd(rows).seq == 2
    assert stats.types == %{"KEY" => 2_001}
    assert stats.apps["Demo.exe"].counts == %{"KEY" => 2_001}
  end

  test "clear removes rows across subscribers and keeps cumulative counters" do
    CaptureStore.ingest([%{"seq" => 1, "ts" => 123, "t" => "FOCUS", "app" => "Demo.exe"}])
    CaptureStore.clear()

    assert_receive {:capture_clear, %{total: 1, active_app: "Demo.exe"}}
    assert {[], %{total: 1}} = CaptureStore.snapshot()
  end

  test "ignores malformed input without losing valid events in the same batch" do
    valid = %{"seq" => 2, "ts" => 123, "t" => "KEY", "f" => 0, "a" => 65, "app" => "Demo.exe"}
    invalid = %{valid | "seq" => 1, "f" => "not raw input flags"}
    assert :ok = CaptureStore.ingest([invalid, valid])
    assert {[%{seq: 2, direction: "down"}], %{total: 1}} = CaptureStore.snapshot()
  end
end
