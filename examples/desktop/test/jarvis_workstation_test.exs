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

    native = %{selection: selection, position: "-", initial: true}
    json = JSON.encode!(packet)
    rows = "O\ncursor-1\t42\t#{json}\ncursor-2\t43\t#{json}\n"
    assert {:ok, [%{"gap" => "source_restart"}, first], "journal:cursor-1", next} =
      H.JournalWatch.decode(rows, native, 2)
    assert first["occurred_us"] == 42
    assert first["fields"]["path"] == "a.txt"
    assert {:ok, [second], "journal:cursor-2", _} =
      H.JournalWatch.decode("O\ncursor-2\t43\t#{json}\n", next, 2)
    refute first["id"] == second["id"]
    assert {:ok, [_, ^first], "journal:cursor-1", _} =
      H.JournalWatch.decode(rows, native, 2)
    assert {:ok, %{items: [_, retained]}} =
      H.WorkstationPage.build(key, spec, cursor, [%{"gap" => "source_restart"}, first], "source_utc")
    assert retained.occurred_us == 42
  end
end
