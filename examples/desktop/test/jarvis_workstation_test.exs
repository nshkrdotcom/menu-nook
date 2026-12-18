defmodule NookDesktop.JarvisWorkstationTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost, as: H
  @id String.duplicate("a", 32)
  @env String.duplicate("b", 32)

  test "Watchexec notifications are scoped and use the same direct batch admission contract" do
    selection = %{"kind" => "ubuntu-files", "id" => @id, "binding" => @env,
      "target" => %{"environment" => "wsl", "distribution" => "fixture", "root" => "/home/fixture/project"}}
    {[_], grants, _} = H.ContinuousSources.enrollment([selection])
    key = {"desktop", @id, "ubuntu-files"}
    spec = grants[key].capture
    packet = %{"tags" => [%{"kind" => "fs", "simple" => "modify", "full" => "Modify(Data(Any))"},
      %{"kind" => "path", "absolute" => "/home/fixture/project/a.txt"},
      %{"kind" => "path", "absolute" => "/home/fixture/project-other/private.txt"},
      %{"kind" => "path", "absolute" => "/home/fixture/project/.env"},
      %{"kind" => "path", "absolute" => "/home/fixture/project/../secret.txt"}]}
    assert [event] = H.Watchexec.normalize(packet, selection, @env)
    # Direct adapter limits: an unparseable/unsupported filesystem message
    # is not quiet collection, and exceeding pending capacity stops the input.
    state = %{selection: selection, session: @env, pending: List.duplicate(event, 256)}
    assert :overflow = H.Watchexec.accept(state, {:eol, JSON.encode!(packet)})
    assert :overflow = H.Watchexec.accept(state, {:noeol, "truncated"})
    assert [%{"gap" => "incomplete"}] = H.Watchexec.normalize(%{"tags" => [%{"kind" => "fs", "simple" => "other"}]}, selection, @env)
    assert [] = H.Watchexec.normalize(%{"tags" => [%{"kind" => "fs", "simple" => "modify"}, %{"kind" => "path", "absolute" => "/home/fixture/project/.env"}]}, selection, @env)
    assert event["fields"]["path"] == "a.txt"
    assert event["fields"]["operation"] == "modify"
    refute Map.has_key?(event, "text")
    assert {:ok, "filesystem.events"} = H.ContinuousSources.representation("windows-files")
    assert {:ok, "process.events"} = H.ContinuousSources.representation("windows-processes")
    assert {:ok, "process.events"} = H.ContinuousSources.representation("ubuntu-processes")
    assert :error = H.ContinuousSources.representation("chrome-navigation")
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert {:ok, %{first: 1, last: 2, items: [_, item]}} =
      H.WorkstationPage.build(key, spec, cursor, [%{"gap" => "source_restart"}, event], "observed_by_host")
    assert item.fields["mechanism"] == "watchexec"
    assert item.fields["coverage"] == "partial"

    run = String.duplicate("a", 32)
    sequence_id = String.duplicate("b", 32)
    first_cursor = "journal:#{run}:cursor-1"
    second_cursor = "journal:#{run}:cursor-2"
    third_cursor = "journal:#{run}:cursor-3"
    alias_cursor = "journal:#{run}:alias-1"
    native = %{selection: selection, position: "-", invocation: "-"}
    json = JSON.encode!(packet)
    rows = "O\ncursor-1\t42\t#{sequence_id}\t1\t#{run}\t#{json}\ncursor-2\t43\t#{sequence_id}\t2\t#{run}\t#{json}\n"
    assert {:ok, [%{"gap" => "source_restart"}, first], ^first_cursor, next} =
      H.JournalWatch.decode(rows, native, 2)
    assert first["occurred_us"] == 42
    assert first["fields"]["path"] == "a.txt"
    assert {:ok, [second], ^second_cursor, _} =
      H.JournalWatch.decode("O\ncursor-2\t43\t#{sequence_id}\t2\t#{run}\t#{json}\n", next, 2)
    refute first["id"] == second["id"]
    assert {:ok, [_, ^first], ^first_cursor, _} =
      H.JournalWatch.decode(rows, native, 2)
    assert {:ok, %{items: [_, retained]}} =
      H.WorkstationPage.build(key, spec, cursor, [%{"gap" => "source_restart"}, first], "source_utc")
    assert retained.occurred_us == 42
    alias_row = String.replace(rows, "cursor-1", "alias-1")
    assert {:ok, [_, ^first], ^alias_cursor, _} = H.JournalWatch.decode(alias_row, native, 2)
    filtered = JSON.encode!(%{"tags" => []})
    assert {:ok, [%{"checkpoint" => true}], ^third_cursor, _} =
      H.JournalWatch.decode("O\ncursor-3\t44\t#{sequence_id}\t3\t#{run}\t#{filtered}\n", next, 2)
    new_run = String.duplicate("c", 32)
    restarted_cursor = "journal:#{new_run}:cursor-3"
    assert {:ok, [%{"gap" => "source_restart"}, _], ^restarted_cursor, _} =
      H.JournalWatch.decode("O\ncursor-3\t44\t#{sequence_id}\t3\t#{new_run}\t#{json}\n", next, 2)
  end
end
