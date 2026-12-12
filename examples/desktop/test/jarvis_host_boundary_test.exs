defmodule NookDesktop.JarvisHostBoundaryTest do
  use ExUnit.Case, async: false
  alias NookDesktop.JarvisHost.{Activity, Console, Scanner, Session, Wire}

  @key String.duplicate("a", 64)
  @host String.duplicate("b", 32)
  @boot String.duplicate("c", 32)
  defp frame(body), do: body <> " " <> Wire.mac(@key, body) <> "\n"

  test "wire authenticates direction, version, fresh challenge and exact fields" do
    challenge = String.duplicate("e", 32)
    body = "J4 N #{@host} 1 #{@boot} #{challenge} 7 arming -"
    check = fn raw -> Wire.response(@key, @host, 1, @boot, challenge, raw) end
    assert {:ok, %{state: :arming, epoch: 7}} = check.(frame(body))

    for bad <- [
          String.replace(body, "J4 N", "J2 N"),
          String.replace(body, "J4 N", "J4 H"),
          String.replace(body, " 7 ", " 07 "),
          String.replace(body, challenge, @boot),
          body <> " alias",
          body <> " ",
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

  test "local browser sessions rotate and can be revoked" do
    start_supervised!(Session)
    Process.register(self(), Activity)
    assert {:ok, session} = NookDesktop.ControlFixture.pair()
    assert {:ok, ^session, %{}} = Session.get(session.token)
    assert {:ok, rotated} = NookDesktop.ControlFixture.pair()
    refute rotated.token == session.token
    assert {:error, :unauthenticated} = Session.get(session.token)
    assert :ok = Session.revoke(rotated.token)
    assert {:error, :unauthenticated} = Session.get(rotated.token)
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

  test "disabled console is no-store, legacy route bypasses private plug" do
    conn = Plug.Test.conn(:get, "/jarvis") |> Console.call([])
    assert conn.status == 503
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store, max-age=0"]
    assert %Plug.Conn{halted: false} = Plug.Test.conn(:get, "/") |> Console.call([])
  end
end
