defmodule NookDesktop.CaptureStoreTest do
  use ExUnit.Case, async: true

  alias NookDesktop.CaptureStore

  test "clipboard and focus events do not reset the session input clock", %{store: store} do
    now = System.system_time(:millisecond)
    event = %{"seq" => 1, "ts" => 10, "utc_ms" => now - 5_000, "t" => "MOVE", "app" => "test.exe"}
    CaptureStore.ingest(store, [event])
    {_, %{last_input_at: time}} = CaptureStore.snapshot(store)
    assert System.monotonic_time(:millisecond) - time >= 4_900

    CaptureStore.ingest(store, [
      %{event | "seq" => 2, "utc_ms" => now, "t" => "FOCUS"},
      %{event | "seq" => 3, "utc_ms" => now, "t" => "CLIP", "app" => "?"}
    ])

    assert {_, %{last_input_at: ^time, apps: %{"test.exe" => %{total: 2}}, total: 3}} =
             CaptureStore.snapshot(store)
  end

  setup do
    start_supervised!({Phoenix.PubSub, name: __MODULE__})
    store = start_supervised!({CaptureStore, name: nil, pubsub: __MODULE__})
    :ok = CaptureStore.subscribe(__MODULE__)
    %{store: store}
  end

  test "bounds the buffer, counts all events, and broadcasts normalized rows", %{store: store} do
    events =
      for seq <- 1..2_001 do
        %{"seq" => seq, "ts" => 123, "t" => "KEY", "f" => 1, "a" => 65, "app" => "Demo.exe"}
      end

    CaptureStore.ingest(store, events)

    assert_receive {:capture_batch, [%{key_class: "activity", direction: "up"} = row | _],
                    %{total: 2_001}},
                   1_000

    refute Map.has_key?(row, :key)
    refute Map.has_key?(row, :a)
    {rows, stats} = CaptureStore.snapshot(store)
    assert length(rows) == 2_000
    assert hd(rows).seq == 2
    assert stats.types == %{"KEY" => 2_001}
    assert stats.apps["Demo.exe"].counts == %{"KEY" => 2_001}
    assert stats.active_app == "Demo.exe"
  end

  test "clear removes rows across subscribers and keeps cumulative counters", %{store: store} do
    CaptureStore.ingest(store, [%{"seq" => 1, "ts" => 123, "t" => "FOCUS", "app" => "Demo.exe"}])
    CaptureStore.clear(store)

    assert_receive {:capture_clear, %{total: 1, active_app: "Demo.exe"}}
    assert {[], %{total: 1}} = CaptureStore.snapshot(store)
  end

  test "ignores malformed input without losing valid events in the same batch", %{store: store} do
    valid = %{"seq" => 2, "ts" => 123, "t" => "KEY", "f" => 0, "a" => 65, "app" => "Demo.exe"}
    invalid = %{valid | "seq" => 1, "f" => "not raw input flags"}
    assert :ok = CaptureStore.ingest(store, [invalid, valid])
    assert {[%{seq: 2, direction: "down"}], %{total: 1}} = CaptureStore.snapshot(store)
  end

  test "counts missing sequences across batches and reconnects without treating a tray restart as loss",
       %{store: store} do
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

    CaptureStore.ingest(store, %{"source" => "first", "after_seq" => 100, "events" => []})

    CaptureStore.ingest(store, %{
      "source" => "first",
      "after_seq" => 100,
      "events" => [event.(103), event.(104)]
    })

    CaptureStore.ingest(store, %{"source" => "first", "after_seq" => 110, "events" => []})
    CaptureStore.ingest(store, %{"source" => "second", "after_seq" => 0, "events" => [event.(1)]})

    {rows, stats} = CaptureStore.snapshot(store)
    assert [%{detail: "Example document", utc_ms: 1_765_000_000_123} | _] = rows
    assert stats.missed == 8
    assert stats.tray_restarts == 1
    assert stats.total == 3
    assert stats.apps["Demo.exe"].last_seen == 1_765_000_000_123
  end
end
