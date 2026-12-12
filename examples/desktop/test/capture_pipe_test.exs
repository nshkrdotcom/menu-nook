defmodule NookDesktop.CapturePipeTest do
  use ExUnit.Case, async: true
  alias Nook.CapturePipe

  defp frame(rest) do
    bytes = rest |> byte_size() |> Integer.to_string() |> String.pad_leading(5, "0")
    ~s({"bytes":"#{bytes}",) <> rest
  end

  defp batch(payload) do
    {:ok, io} = StringIO.open(payload, encoding: :latin1)

    try do
      CapturePipe.read_batch(io)
    after
      StringIO.close(io)
    end
  end

  test "reads exactly one batch at a time across multibyte boundaries" do
    text = <<0x65E5::utf8, 0x1F310::utf8>>
    first = frame(~s("type":"capture_batch","events":[]}\n))
    second = frame(~s("type":"capture_batch","events":[{"title":"#{text}"}]}\n))
    {:ok, io} = StringIO.open(first <> second, encoding: :latin1)
    assert {:ok, %{"events" => []}} = CapturePipe.read_batch(io)
    assert {:ok, %{"events" => [%{"title" => ^text}]}} = CapturePipe.read_batch(io)
    assert {:ok, {"", ""}} = StringIO.close(io)
  end

  test "unframed, truncated, oversized and malformed batches fail closed" do
    payload = ~s("type":"capture_batch","events":[]}\n)

    for bytes <- [
          "{" <> payload,
          binary_part(frame(payload), 0, 10),
          ~s({"bytes":"16385",),
          frame(String.trim(payload)),
          frame(~s("type":"capture_batch","events":1}\n))
        ] do
      assert {:error, :invalid_frame} = batch(bytes)
    end
  end
end
