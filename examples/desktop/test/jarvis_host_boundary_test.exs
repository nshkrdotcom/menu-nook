defmodule NookDesktop.JarvisHostBoundaryTest do
  use ExUnit.Case, async: false
  alias NookDesktop.JarvisHost.{Activity, Console, Scanner, Session, Wire}

  @key String.duplicate("a", 64)
  @host String.duplicate("b", 32)
  @boot String.duplicate("c", 32)
  defp frame(body), do: body <> " " <> Wire.mac(@key, body) <> "\n"

  test "wire authenticates direction, version, fresh challenge and exact fields" do
    body = "J1 N #{@host} 1 #{@boot} 1 active 1 0 - 0 -"
    assert {:ok, %{boot: @boot, state: :active, engaged: true, accepted: nil}} = Wire.response(@key, @host, 1, frame(body))
    assert {:error, :invalid_frame} = Wire.response(@key, @host, 2, frame(body))
    assert {:error, :invalid_frame} = Wire.response(String.duplicate("d", 64), @host, 1, frame(body))
    for bad <- [String.replace(body, "J1 N", "J2 N"), String.replace(body, "J1 N", "J1 H"), body <> " raw-title", String.replace(body, "active 1", "locked 1"), String.replace(body, "active 1 0", "active 1 1")] do
      assert {:error, :invalid_frame} = Wire.response(@key, @host, 1, frame(bad))
    end
    assert {:error, :invalid_frame} = Wire.response(@key, @host, 1, String.duplicate("x", 513))
    request = Wire.request(@key, @host, 1, @boot, "opaque-id")
    assert String.starts_with?(request, "J1 H #{@host} 1 #{@boot} opaque-id ")
  end

  test "review frames authenticate scope and distinguish unchanged presentation" do
    alias NookDesktop.JarvisHost.Card
    card = Card.snapshot("work", "Work", %{"status" => "no_session"}, true)
    raw = Wire.review_request(@key, @host, 3, @boot, card, nil)
    assert String.starts_with?(raw, "J2 H #{@host} 3 #{@boot} recording #{card.revision} work - 576f726b ")
    unchanged = Wire.review_request(@key, @host, 4, @boot, card, card.revision)
    assert String.contains?(unchanged, " 576f726b = ")
    response = frame("J2 N #{@host} 3 #{@boot} #{card.revision} accepted")
    assert :ok = Wire.review_response(@key, @host, 3, @boot, card.revision, response)
    assert {:error, :invalid_review_ack} = Wire.review_response(@key, @host, 4, @boot, card.revision, response)
    assert {:error, :invalid_review_ack} = Wire.review_response(@key, @host, 3, @host, card.revision, response)
    assert Card.snapshot("work", "Work", %{}, false).text == ""
  end

  test "native revisions never go backward or change state at the same revision" do
    old = %{boot: @boot, revision: 4, state: :active, engaged: true, paused: false}
    refute Activity.fresh?(old, %{old | revision: 3})
    refute Activity.fresh?(old, %{old | state: :locked, engaged: false})
    assert Activity.fresh?(old, %{old | revision: 5, state: :locked, engaged: false})
    assert Activity.fresh?(old, %{old | boot: @host, revision: 1})
  end

  test "local browser sessions rotate and can be revoked" do
    start_supervised!(Session)
    assert {:ok, session} = Session.open()
    assert {:ok, ^session, %{}} = Session.get(session.token)
    assert {:ok, rotated} = Session.open()
    refute rotated.token == session.token
    assert {:error, :unauthenticated} = Session.get(session.token)
    assert :ok = Session.revoke(rotated.token)
    assert {:error, :unauthenticated} = Session.get(rotated.token)
  end

  test "strict Git parser discards filenames and rejects unsafe config and truncation" do
    raw = "# branch.head main\0" <> "1 M. metadata private-file\0" <> "1 .M metadata private-file-2\0" <> "? private-name\0"
    assert {:ok, %{"branch" => "main", "staged" => 1, "modified" => 1, "untracked" => 1, "conflicted" => 0}} = Scanner.parse(raw)
    assert {:error, _} = Scanner.parse("# branch.head main")
    assert {:error, _} = Scanner.parse("# branch.head main\0# branch.head other\0")
    assert Scanner.safe_config?("core.repositoryformatversion\n0\0remote.origin.url\nhttps://example.invalid\0")
    refute Scanner.safe_config?("filter.example.clean\nfixture\0")
    refute Scanner.safe_config?("includeif.gitdir:test.path\nfixture\0")
    refute Scanner.safe_config?("core.worktree\nfixture\0")
    refute Scanner.safe_config?("core.bare\nfalse")
    assert {:error, :invalid_checkout} = Scanner.validate("relative/path", %{})
  end

  test "civil time requires an explicit offset and resolves exact UTC" do
    assert {:error, _} = Console.reminder("project", %{"due" => "2030-11-03T01:30:00", "label" => "review"})
    assert {:ok, a} = Console.reminder("project", %{"due" => "2030-11-03T01:30:00-04:00", "label" => "review"})
    assert {:ok, b} = Console.reminder("project", %{"due" => "2030-11-03T01:30:00-05:00", "label" => "review"})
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
