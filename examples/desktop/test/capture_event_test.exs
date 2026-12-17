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

  test "key records expose only coarse activity, never raw codes or chords" do
    raw = Map.merge(@key, %{"a" => 2, "b" => 25, "d" => 3, "f" => 1})
    assert [%{key_class: "navigation", direction: "up", detail: "navigation up"} = row] =
      CaptureEvent.normalize(raw)
    refute Map.has_key?(row, :key)
    refute Map.has_key?(row, :mods)
    assert [%{key_class: "activity"}] = CaptureEvent.normalize(Map.put(raw, "a", 65))
  end
end
