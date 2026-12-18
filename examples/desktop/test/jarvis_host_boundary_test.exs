defmodule NookDesktop.JarvisHostBoundaryTest do
  use ExUnit.Case, async: true


  test "collection binding revokes the browser session immediately" do
    alias NookDesktop.JarvisHost, as: H
    session = start_supervised!({H.Session, activity: self(), name: __MODULE__})
    frame = %{boot: H.id(), epoch: 1, state: :armed}
    assert :ok = H.Session.observe(session, frame, nil)
    assert {:ok, first} = H.Session.open(session)
    assert {:ok, ^first} = H.Session.get(session, first.token)
    assert :ok = H.Session.observe(session, nil, nil)
    assert {:error, :unauthenticated} = H.Session.get(session, first.token)
    assert {:error, :unavailable} = H.Session.open(session)
    assert :ok = H.Session.observe(session, %{frame | epoch: 2, state: :disarmed}, nil)
    assert {:ok, second} = H.Session.open(session)
    refute first.token == second.token
    assert {:error, :unauthenticated} = H.Session.get(session, first.token)
  end

  test "task review bounds distinguish effective time from what was known" do
    alias NookDesktop.JarvisHost.TaskReview

    assert {:ok, 9_223_372_036_854_775_807, 50} =
             TaskReview.bounds(%{"cut" => "", "through" => ""}, 50)

    assert {:ok, 12, 123} =
             TaskReview.bounds(
               %{"cut" => "12", "through" => "1970-01-01T01:00:00.000123+01:00"},
               50
             )

    assert TaskReview.time(123) == "1970-01-01T00:00:00.000123Z"

    for {cut, through} <- [
          {"-1", ""},
          {"3a", ""},
          {"9223372036854775808", ""},
          {"", "2026-01-01T01:02:03"}
        ] do
      assert {:error, :invalid_query} =
               TaskReview.bounds(%{"cut" => cut, "through" => through}, 50)
    end
  end

  test "retained status separates pending observations from corrected task claims" do
    alias NookDesktop.JarvisHost.TaskReview

    view = %{
      measured: %{
        "kind" => "filesystem.events",
        "fields" => %{"operation" => "modify"},
        "occurred_us" => 123
      },
      measured_through: 5,
      interpreted_through: 3,
      interpreted: %{"changes" => [%{"value" => "superseded"}]},
      units: %{
        "pending" => %{groups: 2, observations: 2, failed: 1},
        "processed" => %{groups: 1, observations: 3, failed: 0},
        "unavailable" => %{groups: 1, observations: 4, failed: 0}
      },
      collecting: 1
    }

    task = %{
      id: "123456789",
      status: "active",
      claims: [%{field: "activity", value: %{"value" => "<corrected>"}}]
    }

    html = IO.iodata_to_binary([TaskReview.measurement(view), TaskReview.title(task)])
    assert html =~ "modify"
    assert html =~ "1970-01-01T00:00:00.000123Z"
    assert html =~ "2 observations pending"
    assert html =~ "last interpretation attempt failed for 1 observation"
    assert html =~ "4 observations unavailable"
    assert html =~ "&lt;corrected&gt;"
    refute html =~ "superseded"
    restricted = IO.iodata_to_binary(TaskReview.measurement(%{view | collecting: nil}))
    refute restricted =~ "observations pending"
    refute restricted =~ "attempt failed"
    assert TaskReview.guidance(:check_queue) =~ "before retrying"
    assert TaskReview.guidance(:review_resource) =~ "passage you linked"
    refute TaskReview.guidance(:insufficient) =~ "before retrying"
  end

  test "task review distinguishes owner declarations and escapes interpreted content" do
    alias NookDesktop.JarvisHost.TaskReview

    claims = [
      %{field: "objective", value: %{"basis" => "owner_declared", "value" => "A&B"}},
      %{field: "blocker", value: %{"value" => "<hidden>"}}
    ]

    questions = [%{effective_us: nil, value: %{"text" => "Why?", "missing_fact" => "<cause>"}}]
    html = IO.iodata_to_binary([TaskReview.claims(claims), TaskReview.questions(questions)])
    assert html =~ "(owner declaration) A&amp;B"
    assert html =~ "(inferred) &lt;hidden&gt;"
    assert html =~ "&lt;cause&gt; (undated)"
  end

  test "resumption exposes escaped byte ranges under the claim they support" do
    alias NookDesktop.JarvisHost.TaskReview

    excerpt = %{
      id: "abc",
      occurred_us: 100,
      kind: "editor",
      part: "text",
      extent: [2, 5],
      bytes: "<x>",
      fidelity: "source_text"
    }

    claims = [%{field: "activity", value: %{"value" => "edit"}, excerpts: [excerpt]}]
    html = IO.iodata_to_binary(TaskReview.claims(claims))
    assert html =~ "<details>"
    assert html =~ "1970-01-01T00:00:00.000100Z"
    assert html =~ "abc"
    assert html =~ "text bytes [2, 5)"
    assert html =~ "<pre>&lt;x&gt;</pre>"
  end


end
