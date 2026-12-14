defmodule NookDesktop.JarvisHostBoundaryTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.{Activity, Console, Scanner, Session, Wire}

  alias NookDesktop.JarvisHost.SourceWorker

  test "only identical enrolled document URIs share a resource across editor bindings" do
    alias NookDesktop.JarvisHost.EditorSource
    first = %{"id" => String.duplicate("a", 32), "uri" => "file:///project/a.txt"}
    second = %{first | "id" => String.duplicate("b", 32)}
    other = %{"id" => String.duplicate("c", 32), "uri" => "file:///other/a.txt"}

    enroll = fn selections ->
      {descriptors, grants, sources} = EditorSource.enrollment(%{}, selections)
      assert map_size(sources) == 3

      Map.new(descriptors, fn d ->
        assert d.locator == grants[d.stream].capture.locator
        refute d.locator =~ "a.txt"
        {sources[d.stream].id, d.locator}
      end)
    end

    resources = enroll.([first, second, other])
    assert resources[first["id"]] == resources[second["id"]]
    refute resources[first["id"]] == resources[other["id"]]
    assert resources == enroll.([other, second, first])
  end

  def next(test, :cursor, :spec) do
    send(test, :body_read)
    :exhausted
  end

  defp start_read do
    state = %{
      gate: self(),
      lease: :lease,
      spec: :spec,
      key: :stream,
      manager: self(),
      source: %{adapter: __MODULE__},
      adapter_state: self(),
      cursor: :cursor
    }

    reader = Task.async(fn -> SourceWorker.handle_info(:read, state) end)
    pid = reader.pid
    assert_receive {:source_status, ^pid, :stream, :waiting}, 1000
    assert_receive {:"$gen_call", request, {:reserve, :lease, :spec}}, 1000
    {reader, request}
  end

  test "a fenced credit wait never enters the adapter" do
    {reader, request} = start_read()
    GenServer.reply(request, {:error, :stale_epoch})
    assert {:stop, :normal, _} = Task.await(reader)
    refute_received :body_read
    refute_received {:source_status, _, _, :reading}
  end

  test "a source reports reading only after it owns and redeems credit" do
    {reader, request} = start_read()
    GenServer.reply(request, {:ok, :ticket})
    assert_receive {:"$gen_call", begin_read, {:begin_read, :ticket}}, 1000
    refute_received {:source_status, _, _, :reading}
    refute_received :body_read
    GenServer.reply(begin_read, :ok)
    assert_receive {:source_status, _, :stream, :reading}, 1000
    assert_receive :body_read, 1000
    assert_receive {:"$gen_call", release, {:release, :ticket}}, 1000
    GenServer.reply(release, :ok)
    assert {:noreply, _} = Task.await(reader)
    assert_received {:source_status, _, :stream, :exhausted}
    refute_received :body_read
  end

  @key String.duplicate("a", 64)
  @host String.duplicate("b", 32)
  @boot String.duplicate("c", 32)
  defp frame(body), do: body <> " " <> Wire.mac(@key, body) <> "\n"

  test "worst case J4 state is 500 bytes and recorder values round trip" do
    challenge = String.duplicate("e", 32)
    max = 9_223_372_036_854_775_807

    recorder =
      Base.encode16(<<1::64, 2::64, 3::64, 4::64, 5::64, 6::32, 7::32, 8::32, 1::32>>,
        case: :lower
      )

    raw =
      frame(
        "J4 N #{@host} #{max} #{@boot} #{challenge} #{max} inactive #{String.duplicate("f", 168)} #{recorder}"
      )

    assert byte_size(raw) == 500

    assert {:ok,
            %{
              recorder: %{
                mouse_received: 1,
                window_received: 2,
                excluded: 3,
                committed: 4,
                known_lost: 5,
                queued_bytes: 6,
                oldest_ms: 7,
                heartbeat_ms: 8,
                state: :recording
              }
            }} = Wire.response(@key, @host, max, @boot, challenge, raw)
  end

  test "wire authenticates direction, version, fresh challenge and exact fields" do
    challenge = String.duplicate("e", 32)
    counts = "ffffffff" <> String.duplicate("00000000", 19) <> "00000003"

    body =
      "J4 N #{@host} 1 #{@boot} #{challenge} 7 arming #{counts} #{String.duplicate("0", 112)}"

    check = fn raw -> Wire.response(@key, @host, 1, @boot, challenge, raw) end

    assert {:ok,
            %{
              state: :arming,
              epoch: 7,
              metrics: %{"focus_changes" => 4_294_967_295, "retained_depth" => 3}
            }} = check.(frame(body))

    for reason <- [:locked, :inactive, :unknown] do
      assert {:ok, %{state: :locked, reported_state: ^reason}} =
               check.(frame(String.replace(body, "arming", Atom.to_string(reason))))
    end

    for bad <- [
          String.replace(body, "J4 N", "J2 N"),
          String.replace(body, "J4 N", "J4 H"),
          String.replace(body, " 7 ", " 07 "),
          String.replace(body, challenge, @boot),
          body <> " alias",
          body <> " ",
          body <> "0",
          String.replace(body, counts, "00"),
          String.replace(body, counts, String.upcase(counts)),
          String.replace(body, "arming", "active")
        ] do
      assert {:error, :invalid_frame} = check.(frame(bad))
    end

    assert {:error, _} = check.(String.duplicate("x", 513))
    assert {:error, _} = Wire.response(@key, @host, 2, @boot, challenge, frame(body))
    assert {:error, _} = Wire.response(@host, @host, 1, @boot, challenge, frame(body))

    assert Wire.request(@key, @host, 1, @boot, challenge, :confirm_arm, 7) ==
             frame("J4 H #{@host} 1 #{@boot} #{challenge} confirm_arm 7")
  end

  test "cards bind challenge and epoch and hide non-ready content" do
    alias NookDesktop.JarvisHost.Card
    card = Card.snapshot("work", "Work", %{"status" => "no_session"}, true)
    f = %{boot: @boot, epoch: 7}
    raw = Wire.review_request(@key, @host, 3, f, @host, card)

    assert raw ==
             frame("J4 H #{@host} 3 #{@boot} #{@host} card 7 recording #{card.revision} - - - -")

    ack = frame("J4 N #{@host} 3 #{@boot} #{@host} 7 card #{card.revision} accepted")
    assert :ok = Wire.review_response(@key, @host, 3, f, @host, card.revision, ack)
    assert {:error, _} = Wire.review_response(@key, @host, 4, f, @host, card.revision, ack)

    assert {:error, _} =
             Wire.review_response(@key, @host, 3, %{f | epoch: 8}, @host, card.revision, ack)

    assert Card.snapshot("work", "Work", %{}, false).text == ""
  end

  test "only confirmation advances arming to armed at a fixed epoch" do
    old = %{boot: @boot, epoch: 4, state: :arming}
    refute Activity.fresh?(old, %{old | epoch: 3})
    refute Activity.fresh?(old, %{old | state: :disarmed})
    assert Activity.fresh?(old, %{old | state: :armed})
    refute Activity.fresh?(old, %{old | boot: @host, epoch: 5})
  end

  test "tabs share one desktop until lock or native restart" do
    owner = start_supervised!({Session, name: nil, activity: self()})
    assert {:error, :unavailable} = Session.open(owner)
    assert {:ok, session} = NookDesktop.ControlFixture.desktop(owner)
    assert {:ok, ^session, %{}} = Session.open(owner)
    assert {:ok, ^session, %{}} = Session.get(owner, session.token)
    assert {:ok, rotated} = NookDesktop.ControlFixture.desktop(owner)
    refute rotated.token == session.token
    assert {:error, :unauthenticated} = Session.get(owner, session.token)
    assert :ok = Session.observe(owner, %{state: :locked}, nil)
    assert {:error, :unavailable} = Session.open(owner)
    assert {:error, :unauthenticated} = Session.get(owner, rotated.token)
  end

  test "strict Git parser discards filenames and rejects unsafe config and truncation" do
    raw =
      "# branch.head main\0" <>
        "1 M. metadata private-file\0" <> "1 .M metadata private-file-2\0" <> "? private-name\0"

    assert {:ok,
            %{
              "branch" => "main",
              "staged" => 1,
              "modified" => 1,
              "untracked" => 1,
              "conflicted" => 0
            }} = Scanner.parse(raw)

    assert {:error, _} = Scanner.parse("# branch.head main")
    assert {:error, _} = Scanner.parse("# branch.head main\0# branch.head other\0")

    assert Scanner.safe_config?(
             "core.repositoryformatversion\n0\0remote.origin.url\nhttps://example.invalid\0"
           )

    refute Scanner.safe_config?("filter.example.clean\nfixture\0")
    refute Scanner.safe_config?("includeif.gitdir:test.path\nfixture\0")
    refute Scanner.safe_config?("core.worktree\nfixture\0")
    refute Scanner.safe_config?("core.bare\nfalse")
    assert {:error, :invalid_checkout} = Scanner.validate("relative/path", %{})
  end

  test "evidence coverage reports truncated search and omitted memory segments" do
    alias NookDesktop.JarvisHost.TaskReview

    answer = %{
      lexical_coverage: :limited,
      memory: :partial,
      memory_coverage: %{eligible: 6, queried: 4, matched: 3, failed: 1, skipped: 2}
    }

    html = IO.iodata_to_binary(TaskReview.coverage(answer))
    assert html =~ "Local results are limited"
    assert html =~ "4 of 6 eligible segments"
    assert html =~ "3 returned source references"
    assert TaskReview.discovery(:owner_link) =~ "linked by you"
    assert TaskReview.discovery(:semantic_candidate) =~ "memory search"
    assert html =~ "1 failed. 2 skipped"
    assert html =~ "complete source references"

    refute IO.iodata_to_binary(TaskReview.coverage(%{answer | memory: :available})) =~
             "Memory coverage is partial"

    unavailable = %{lexical_coverage: :clock_uncertain, memory_coverage: nil}
    html = IO.iodata_to_binary(TaskReview.coverage(unavailable))
    assert html =~ "expiry clock"
    refute html =~ "Memory search"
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
        "kind" => "desktop.accessibility",
        "fields" => %{"role" => "queue_ack"},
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
    assert html =~ "Control reported queued"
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

  test "a revision compares only complete cited buffers of the same document in time order" do
    alias NookDesktop.JarvisHost.TaskReview

    editor = fn id, time, bytes ->
      %{
        id: id,
        occurred_us: time,
        bytes: bytes,
        extent: [0, byte_size(bytes)],
        full_bytes: byte_size(bytes),
        resource: "document",
        kind: "editor.change",
        fidelity: "source_text",
        part: "text"
      }
    end

    first = editor.("a", 1, "Keep café old")
    last = editor.("b", 2, "Keep café <new>")

    render = fn prior, revision ->
      claim = %{
        field: "activity",
        value: %{"value" => "Review", "revision" => "r2"},
        excerpts: [last, prior]
      }

      IO.iodata_to_binary(
        TaskReview.resumption(%{revision: revision, claims: [claim], guidance: :insufficient})
      )
    end

    html = render.(first, "r2")
    assert html =~ "<del>old</del>"
    assert html =~ "<ins>&lt;new&gt;</ins>"
    refute html =~ "<new>"
    refute render.(%{first | resource: "other"}, "r2") =~ "<ins>"
    refute render.(%{first | full_bytes: 9000}, "r2") =~ "<ins>"
    refute render.(%{first | occurred_us: 2}, "r2") =~ "<ins>"
    refute render.(first, "r3") =~ "<ins>"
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

  test "civil time requires an explicit offset and resolves exact UTC" do
    assert {:error, _} =
             Console.reminder("project", %{"due" => "2030-11-03T01:30:00", "label" => "review"})

    assert {:ok, a} =
             Console.reminder("project", %{
               "due" => "2030-11-03T01:30:00-04:00",
               "label" => "review"
             })

    assert {:ok, b} =
             Console.reminder("project", %{
               "due" => "2030-11-03T01:30:00-05:00",
               "label" => "review"
             })

    assert b["due_at_ms"] - a["due_at_ms"] == 3_600_000
    assert a["timezone"] == "UTC-04:00"
  end
end
