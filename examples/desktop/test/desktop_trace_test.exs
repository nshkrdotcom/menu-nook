defmodule NookDesktop.DesktopTraceTest do
  use ExUnit.Case, async: false
  alias NookDesktop.JarvisHost.DesktopTrace

  @moduletag :tmp_dir

  setup do
    start_supervised!(Jarvis.Diagnostics)
    :ok
  end

  test "idle samples, rejection and rotation preserve only operational data", %{tmp_dir: dir} do
    pid = start_supervised!({DesktopTrace, dir: dir, max_bytes: 1})
    path = Path.join(dir, "desktop-trace.jsonl")
    live = {"desktop", "native", "live"}

    DesktopTrace.observe(%{
      reported_state: :locked,
      boot: "secret-marker",
      metrics: %{"actions" => 0},
      epoch: 8
    })

    DesktopTrace.source(live, :empty)
    DesktopTrace.source(live, {:live, %{events: [%{role: :gap, context: "secret-marker"}]}})
    for _ <- 1..4, do: DesktopTrace.source(live, {:error, "secret-marker"})
    flush(pid)
    refute File.read!(path) =~ "secret-marker"

    assert %{
             "desktop" => %{"host" => %{"coalesced" => 1, "gap" => 1, "other" => 4}},
             "events" => [%{"event" => "source_failure", "reason" => "other"}]
           } = read(path)

    flush(pid)
    assert read(path)["events"] == []
    assert length(read(path <> ".1")["events"]) == 1
    DesktopTrace.disconnected()
    flush(pid)
    assert read(path <> ".1")["events"] == []
    assert read(path)["desktop"]["state"] == "disconnected"
  end

  test "failed writes retry without advancing the event cursor", %{tmp_dir: dir} do
    missing = Path.join(dir, "missing")
    pid = start_supervised!({DesktopTrace, dir: missing})
    for i <- 1..260, do: Jarvis.Diagnostics.emit(:journal_admission, %{first_seq: i})
    flush(pid)
    assert DesktopTrace.snapshot().history == :write_failed
    File.mkdir!(missing)
    flush(pid)
    assert DesktopTrace.snapshot().history == :ok
    assert %{"missed" => 4, "last_seq" => 260} = read(Path.join(missing, "desktop-trace.jsonl"))
  end

  defp flush(pid) do
    send(pid, :flush)
    :sys.get_state(pid)
  end

  defp read(path), do: path |> File.read!() |> JSON.decode!()
end
