defmodule NookDesktop.JarvisExportRecordsTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.ExportRecords

  test "ActivityWatch heartbeat changes revision rather than occurrence" do
    event = %{
      "id" => 1,
      "timestamp" => "2026-01-01T00:00:00Z",
      "duration" => 1,
      "data" => %{"status" => "not-afk"}
    }

    export = fn e -> JSON.encode!(%{"buckets" => %{"afk" => %{"events" => [e]}}}) end
    assert {:ok, [a]} = ExportRecords.decode("activitywatch", export.(event))

    assert {:ok, [b]} =
             ExportRecords.decode("activitywatch", export.(Map.put(event, "duration", 2)))

    assert a.key == b.key
    refute a.revision == b.revision
    assert b.fields["duration_us"] == 2_000_000
  end

  test "archive chunks preserve UTF-8 and exact byte extents" do
    bytes = String.duplicate("a", 16_383) <> <<195, 169>> <> "tail"

    json =
      JSON.encode!(%{
        "schema" => 1,
        "document_id" => "doc",
        "revision" => "r1",
        "format" => "text",
        "text" => bytes
      })

    assert {:ok, [a, b]} = ExportRecords.decode("archive", json)
    assert [first] = a.parts
    assert [second] = b.parts
    assert first["extent"] == [0, 16_383]
    assert second["extent"] == [16_383, byte_size(bytes)]
    assert Base.decode64!(first["bytes"]) <> Base.decode64!(second["bytes"]) == bytes
  end

  test "runner and bookmark retain distinct native identities" do
    report = %{
      "schema" => 1,
      "run" => "r",
      "revision" => "rev",
      "started_at" => "2026-01-01T00:00:00Z",
      "suites" => [
        %{"name" => "suite", "cases" => [%{"id" => "1", "name" => "case", "outcome" => "failed"}]}
      ]
    }

    assert {:ok, [run]} = ExportRecords.decode("runner", JSON.encode!(report))
    assert run.key == ["r", "suite", "1"]
    assert run.fields["outcome"] == "failed"

    tree = %{
      "version" => 1,
      "roots" => %{
        "bookmark_bar" => %{
          "type" => "folder",
          "name" => "bar",
          "children" => [
            %{"type" => "url", "id" => "1", "name" => "Example", "url" => "https://example.com"}
          ]
        }
      }
    }

    assert {:ok, [bookmark]} = ExportRecords.decode("bookmark", JSON.encode!(tree))
    assert bookmark.key == "1"
    assert {:error, :invalid_export} = ExportRecords.decode("runner", JSON.encode!(tree))
  end
end
