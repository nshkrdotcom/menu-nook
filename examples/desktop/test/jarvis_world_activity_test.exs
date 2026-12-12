defmodule NookDesktop.JarvisWorldActivityTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.{Card, World}

  test "background inference is reserved for the armed pin and exact qualified local route" do
    local = %{
      "id" => "local",
      "model" => "esc-qwen3:14b-nothink",
      "mode" => "local",
      "structured" => true
    }

    model = local["model"]
    assert World.background_route([local], model, true, true) == "local"

    for routes <- [[], [Map.put(local, "mode", "cloud")], [Map.put(local, "structured", false)]] do
      assert World.background_route(routes, model, true, true) == nil
    end

    assert World.background_route([local], model, false, true) == nil
    assert World.background_route([local], model, true, false) == nil
    assert World.background_route([local], nil, true, true) == nil
  end

  test "world interpretation can produce a ready card without granting checkpoint approval" do
    item = %{"text" => "A coarse activity interval ended.", "evidence_ids" => ["evidence-id"]}
    row = %{"status" => "accepted", "result" => %{"summary" => item}}
    world = %{"interpretations" => [row]}
    ready = Card.snapshot("work", "Work", %{}, true, world)
    assert ready.state == "ready"
    assert ready.review_revision == nil
    assert ready.text =~ "not verified fact"
    assert ready.text =~ "evidence-id"

    pending =
      Card.snapshot("work", "Work", %{}, true, %{
        "interpretations" => [%{"status" => "running"}, row]
      })

    assert pending.state == "pending"
    assert Card.snapshot("work", "Work", %{}, false, world).text == ""

    failed =
      Card.snapshot("work", "Work", %{}, true, %{
        "interpretations" => [
          %{"status" => "failed", "reason" => "invalid_interpretation_reference"}
        ]
      })

    assert failed.state == "recording"
    assert failed.text =~ "invalid_interpretation_reference"
    assert failed.text =~ "No accepted interpretation yet."
  end
end

if Code.ensure_loaded?(Jarvis) do
  defmodule NookDesktop.JarvisWorldFrameTest do
    use ExUnit.Case, async: true
    alias NookDesktop.JarvisHost.World

    test "native frame translation seeds, heartbeats and closes one coarse episode" do
      server =
        start_supervised!(
          {Jarvis, sources: ["desktop"], projects: ["work"], source_ttl_ms: 15_000}
        )

      active = %{state: :active, engaged: true}
      idle = %{state: :idle, engaged: false}
      assert {:ok, generation, 3} = World.ingest(server, "desktop", nil, 0, "work", active, nil)

      assert {:ok, ^generation, 4} =
               World.ingest(server, "desktop", generation, 3, "work", active, active)

      assert {:ok, ^generation, 7} =
               World.ingest(server, "desktop", generation, 4, "work", idle, active)

      assert {:ok, [%{"project_id" => "work", "reason" => reason}]} =
               Jarvis.activity_history(server, "work")

      assert reason in ["idle", "session_inactive"]
      assert {:ok, %{"project_id" => "work"}} = World.frame(server, "work")
      assert :ok = Jarvis.pause(server)
      assert {:error, "paused"} = World.frame(server, "work")
    end
  end
end
