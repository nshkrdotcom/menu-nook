defmodule NookDesktop.CaptureEventTest do
  use ExUnit.Case, async: true

  alias NookDesktop.CaptureEvent

  @key %{"seq" => 1, "ts" => 42, "t" => "KEY", "app" => "test.exe", "b" => 25}

  test "exposes clipboard metadata without copying content fields into the event" do
    raw =
      Map.merge(@key, %{
        "t" => "CLIP",
        "f" => 2,
        "a" => -1,
        "b" => 5,
        "c" => -1,
        "text" => "private"
      })

    assert [
             %{
               clipboard: %{
                 sequence: 4_294_967_295,
                 formats: ["text", "image"],
                 status: "truncated"
               }
             } = row
           ] =
             CaptureEvent.normalize(raw)

    refute Map.has_key?(row, :text)
    refute row.detail =~ "private"
  end

  test "legacy keys without a modifier mask remain plain" do
    assert [%{key: "P", mods: 0, detail: "P down · scan 0x19"}] =
             CaptureEvent.normalize(Map.put(@key, "a", ?P))
  end

  test "preserves the mask while displaying modifiers in chord order" do
    assert [%{key: "P", mods: 3, direction: "up", detail: "Ctrl+Shift+P up · scan 0x19"}] =
             CaptureEvent.normalize(Map.merge(@key, %{"a" => ?P, "d" => 3, "f" => 1}))
  end

  test "does not prefix a modifier key with its own modifier family" do
    for {key, name, mask} <- [
          {16, "Shift", 1},
          {163, "Right Ctrl", 2},
          {18, "Alt", 4},
          {92, "Right Win", 8}
        ] do
      assert [%{mods: ^mask, detail: detail}] =
               CaptureEvent.normalize(Map.merge(@key, %{"a" => key, "d" => mask}))

      assert detail == "#{name} down · scan 0x19"
    end
  end
end
