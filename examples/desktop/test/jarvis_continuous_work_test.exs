defmodule NookDesktop.JarvisContinuousWorkTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost, as: H
  @id String.duplicate("a", 32)
  @window String.duplicate("b", 32)
  @content {"desktop", "native-content", "uia"}
  @vision {"desktop", "native-vision", "frame"}
  @audio {"desktop", "native-audio", "audio"}

  defp config(selections, purposes \\ []) do
    H.JournalProfile.configured(
      %{dir: System.tmp_dir!(), helper: nil, model: nil, models: [], qualified_models: []},
      %{"continuous_sources" => selections, "source_purposes" => purposes}
    )
  end

  test "content, visual, WSL and audio are separate explicit enrollments, not default capture" do
    default = config([])

    assert Map.keys(default.sources) |> Enum.sort() ==
             Enum.sort([{"desktop", "native", "live"}, {"desktop", "native", "measured"}])

    selected =
      config([
        %{"kind" => "uia", "target" => @id},
        %{"kind" => "vision", "target" => @id},
        %{"kind" => "wsl", "id" => @id, "binding" => @window}
      ])

    assert %{capture: %{representation: "desktop.content"}, interpret_granted: false} =
             selected.live_grants[@content]

    assert %{capture: %{representation: "desktop.visual"}} = selected.live_grants[@vision]

    assert %{capture: %{representation: "workspace.events"}} =
             selected.live_grants[{"desktop", @id, "guest"}]

    refute Map.has_key?(selected.sources, @audio)

    assert %{capture: %{representation: "audio.chunks"}} =
             config([%{"kind" => "audio", "target" => @id}]).live_grants[@audio]
  end

  test "source purpose selection does not grant interpretation, answering or capture to another lane" do
    selected =
      config(
        [%{"kind" => "uia", "target" => @id}, %{"kind" => "vision", "target" => @id}],
        [%{"stream" => Tuple.to_list(@content), "purposes" => ["answer", "interpret"]}]
      )

    assert selected.live_grants[@content].interpret_granted
    assert selected.live_grants[@content].answer
    refute selected.live_grants[@vision].interpret_granted
    refute selected.live_grants[@vision].answer
    refute Map.has_key?(selected.live_grants, @audio)
  end

  defp text_page(key, text) do
    JSON.encode!(%{
      "version" => 1,
      "stream" => Tuple.to_list(key),
      "first" => 1,
      "last" => 1,
      "previous" => nil,
      "following" => Base.encode64("one"),
      "items" => [
        %{
          "kind" => "desktop.text",
          "key" => "occ-1",
          "revision" => "1",
          "resource" => "desktop:" <> @window,
          "representation" => "desktop.content",
          "occurred_us" => 1,
          "time_basis" => "source_utc",
          "uncertainty_us" => nil,
          "origins" => [["uia", 1, 1, nil, 1, 2]],
          "fields" => %{
            "window" => @window,
            "control" => @id,
            "mechanism" => "uia_text",
            "coverage" => "complete",
            "protected" => false
          },
          "parts" => [
            %{
              "key" => "text",
              "media" => "text/plain",
              "fidelity" => "source_text",
              "bytes" => Base.encode64(text),
              "extent" => nil
            }
          ]
        }
      ]
    })
  end

  test "retained pages cannot be replayed into a differently granted stream" do
    c = config([%{"kind" => "uia", "target" => @id}, %{"kind" => "vision", "target" => @id}])
    bytes = text_page(@content, "Export failed: destination read-only")

    assert {:ok, %{first: 1, last: 1, items: [item]}} =
             H.RetainedPage.decode(bytes, @content, c.live_grants[@content].capture)

    assert [%{bytes: "Export failed: destination read-only"}] = item.parts

    assert {:error, :invalid_page} =
             H.RetainedPage.decode(bytes, @vision, c.live_grants[@vision].capture)

    assert {:error, :invalid_page} =
             H.RetainedPage.decode(bytes, @content, %{c.live_grants[@content].capture | wire: 10})
  end

  @tag :sprint
  test "enrolled native content rejects unsigned pages and issues a reserved read" do
    c = config([%{"kind" => "uia", "target" => @id}])
    bytes = text_page(@content, "Export failed: destination read-only")
    test_pid = self()
    # Implement versioned authenticated transport in ContinuousSource. This
    # fixture represents the native producer, not a second admission authority.
    transport = %{
      key: @id <> @id,
      session: @window,
      helper: "fixture",
      dir: "fixture",
      exchange: fn _key, request ->
        send(test_pid, {:read_request, request})
        {:ok, bytes}
      end
    }

    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    source = Map.merge(c.sources[@content], %{boot: @id, epoch: 1, transport: transport})
    assert {:ok, state} = H.ContinuousSource.init(source, @content, cursor)
    # Test adapter needs a signed response builder (not raw JSON acceptance).
    # Agent: replace this fixture exchange with the versioned signed fixture
    # and preserve the assertion that no page crosses a wrong stream/epoch.
    assert {:error, reason} =
             H.ContinuousSource.next(state, cursor, c.live_grants[@content].capture)

    assert reason in [:invalid_frame, :invalid_mac]
    assert_received {:read_request, _}
  end

  @tag :sprint
  test "new lanes report unavailable, never successful capture, on a lost binding" do
    c = config([%{"kind" => "uia", "target" => @id}])
    source = Map.merge(c.sources[@content], %{boot: @id, epoch: 1, transport: %{}})

    assert {:error, :unavailable} =
             H.ContinuousSource.init(source, @content, %{next_seq: 1, checkpoint: nil})
  end
end
