defmodule NookDesktop.CapturePipeTest do
  use ExUnit.Case, async: false

  defmodule Handler do
    def handle_capture(batch), do: send(Process.whereis(__MODULE__), {:batch, batch})
  end

  @tag :tmp_dir
  test "delivers short length-prefixed NDJSON frames and preserves multibyte text", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "framed.ndjson")
    on_exit(fn -> File.rm(path) end)

    frame = fn rest ->
      bytes = rest |> byte_size() |> Integer.to_string() |> String.pad_leading(5, "0")
      ~s({"bytes":"#{bytes}",) <> rest
    end

    File.write!(path, [
      frame.(~s("type":"capture_batch","events":[]}\n)),
      frame.(~s("type":"capture_batch","events":[{"title":"雪"}]}\n))
    ])

    Process.register(self(), Handler)
    start_supervised!({Nook.CapturePipe, handler: Handler, pipe: String.to_charlist(path)})

    assert_receive {:batch, %{"events" => []}}
    assert_receive {:batch, %{"events" => [%{"title" => "雪"}]}}
  end

  @tag :tmp_dir
  test "still reads the legacy unframed stream", %{tmp_dir: dir} do
    path = Path.join(dir, "legacy.ndjson")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, ~s({"type":"capture_batch","events":[{"seq":7}]}\n))
    Process.register(self(), Handler)
    start_supervised!({Nook.CapturePipe, handler: Handler, pipe: String.to_charlist(path)})

    assert_receive {:batch, %{"events" => [%{"seq" => 7}]}}
  end
end
