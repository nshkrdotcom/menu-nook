defmodule NookDesktop.JarvisWorkTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.{Wire, Work}

  @grant %{"project_id" => "work", "application" => "code", "resource" => "lib/work.ex",
    "retain" => true, "local_inference" => true}
  @facts %{"branch" => "main", "modified" => 1, "staged" => 0,
    "untracked" => 0, "conflicted" => 0}

  test "grant is exact and bounded; same-count edits produce different revisions" do
    assert Work.valid_grant?(nil)
    assert Work.valid_grant?(@grant)
    refute Work.valid_grant?(Map.put(@grant, "retain", false))
    refute Work.valid_grant?(Map.put(@grant, "application", "browser"))
    refute Work.valid_grant?(Map.put(@grant, "extra", true))
    for path <- ["../work.ex", "C:/work.ex", "a//b.ex", "a\\b.ex", "a/.env.txt", "a/COM1.txt", "a/credentials.txt", "a.exe"] do
      refute Work.valid_grant?(Map.put(@grant, "resource", path))
    end
    assert {:error, :resource_withheld} = Work.sample(@grant, "password = abc", @facts)
    assert {:error, :resource_withheld} = Work.sample(@grant, String.duplicate("x", 2049), @facts)
    assert {:ok, first} = Work.sample(@grant, "def value, do: 1", @facts)
    assert {:ok, second} = Work.sample(@grant, "def value, do: 2", @facts)
    assert first["resource_id"] == second["resource_id"]
    assert first["scan"] == second["scan"]
    refute first["revision"] == second["revision"]
  end

  test "J3 correlates alias, session and proof; legacy wire remains distinct" do
    key = String.duplicate("c", 64)
    session = String.duplicate("a", 32)
    boot = String.duplicate("b", 32)
    assert Wire.request(key, session, 7, boot, nil, "code") =~ "J3 H #{session} 7 #{boot} - code "
    signed = fn body -> body <> " " <> Wire.mac(key, body) <> "\n" end
    raw = signed.("J3 N #{session} 7 #{boot} 1 active 1 0 - 0 - code")
    assert {:ok, %{application: "code", semantic: true}} = Wire.response(key, session, 7, raw, "code")
    assert {:error, :invalid_frame} = Wire.response(key, session, 7, raw, "notepad")
    assert {:error, :invalid_frame} = Wire.response(key, session, 8, raw, "code")
    assert {:error, :invalid_frame} = Wire.response(key, session, 7, raw)
    paused = signed.("J3 N #{session} 7 #{boot} 1 unknown 0 1 - 0 - code")
    assert {:error, :invalid_frame} = Wire.response(key, session, 7, paused, "code")
    hidden = signed.("J3 N #{session} 7 #{boot} 1 unknown 0 1 - 0 - -")
    assert {:ok, %{application: nil, paused: true}} = Wire.response(key, session, 7, hidden, "code")
    legacy = signed.("J1 N #{session} 7 #{boot} 1 active 1 0 - 0 -")
    assert {:ok, %{application: nil, semantic: false}} = Wire.response(key, session, 7, legacy)
  end
end
