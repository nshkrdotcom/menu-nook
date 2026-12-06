defmodule NookDesktop.CaptureStoreTest do
  use ExUnit.Case, async: false

  alias NookDesktop.CaptureStore

  test "clipboard and focus events do not reset the session input clock" do
    now = System.system_time(:millisecond)
    event = %{"seq" => 1, "ts" => 10, "utc_ms" => now - 5_000, "t" => "MOVE", "app" => "test.exe"}
    CaptureStore.ingest([event])
    {_, %{last_input_at: time}} = CaptureStore.snapshot()
    assert System.monotonic_time(:millisecond) - time >= 4_900

    CaptureStore.ingest([
      %{event | "seq" => 2, "utc_ms" => now, "t" => "FOCUS"},
      %{event | "seq" => 3, "utc_ms" => now, "t" => "CLIP", "app" => "?"}
    ])

    assert {_, %{last_input_at: ^time, apps: %{"test.exe" => %{total: 2}}, total: 3}} =
             CaptureStore.snapshot()
  end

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
    assert stats.active_app == "Demo.exe"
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

  test "counts missing sequences across batches and reconnects without treating a tray restart as loss" do
    event = fn seq ->
      %{
        "seq" => seq,
        "ts" => 123,
        "utc_ms" => 1_765_000_000_123,
        "t" => "TITLE",
        "title" => "Example document",
        "app" => "Demo.exe"
      }
    end

    CaptureStore.ingest(%{"source" => "first", "after_seq" => 100, "events" => []})

    CaptureStore.ingest(%{
      "source" => "first",
      "after_seq" => 100,
      "events" => [event.(103), event.(104)]
    })

    CaptureStore.ingest(%{"source" => "first", "after_seq" => 110, "events" => []})
    CaptureStore.ingest(%{"source" => "second", "after_seq" => 0, "events" => [event.(1)]})

    {rows, stats} = CaptureStore.snapshot()
    assert [%{detail: "Example document", utc_ms: 1_765_000_000_123} | _] = rows
    assert stats.missed == 8
    assert stats.tray_restarts == 1
    assert stats.total == 3
    assert stats.apps["Demo.exe"].last_seen == 1_765_000_000_123
  end
end
