defmodule NookDesktop.JarvisNativeProcessTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Contracts.EvidenceIdentity
  alias Jarvis.Core.SourceItem

  @id String.duplicate("a", 32)
  @binding String.duplicate("b", 32)
  @sid "S-1-5-21-1-2-3-1001"
  @guid "{12345678-1234-1234-1234-123456789abc}"
  @time "2026-12-17T22:00:00.1234567Z"
  @win %{"kind" => "windows-processes", "id" => @id, "binding" => @binding,
    "target" => %{"environment" => "windows", "account" => "TEST\\Owner", "sid" => @sid, "project_root" => "C:/projects"}}
  @linux %{"kind" => "ubuntu-processes", "id" => @id, "binding" => @binding,
    "target" => %{"environment" => "wsl", "distribution" => "ubuntu26-dev", "uid" => 1000, "root" => "/home/home/projects"}}
  @attrs %{"jarvis.distribution" => "ubuntu26-dev"}
  @node "01234567-0123-0123-0123-0123456789ab_401_402"

  defp xml(event, fields, channel \\ "Microsoft-Windows-Sysmon/Operational", provider \\ "Microsoft-Windows-Sysmon") do
    data = fields |> Enum.reject(fn {_, value} -> is_nil(value) end) |> Enum.map_join("", fn {k, v} -> "<Data Name='#{k}'>#{v}</Data>" end)
    """
    <Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System>
    <Provider Name='#{provider}'/><EventID>#{event}</EventID><EventRecordID>#{event + 100}</EventRecordID>
    <TimeCreated SystemTime='#{@time}'/><Channel>#{channel}</Channel><Computer>fixture</Computer>
    </System><EventData>#{data}</EventData></Event>
    """
  end

  defp sysmon(overrides \\ %{}) do
    xml(1, Map.merge(%{"User" => "test\\owner", "Image" => "C:\\Tools\\git.exe", "CurrentDirectory" => "C:\\projects\\Repo",
      "ProcessId" => "42", "ProcessGuid" => @guid, "CommandLine" => "private-marker"}, overrides))
  end

  defp packet(bodies, attrs \\ %{}) do
    attributes = for {k, v} <- attrs, do: %{"key" => k, "value" => if(is_integer(v), do: %{"intValue" => Integer.to_string(v)}, else: %{"stringValue" => v})}
    records = for body <- bodies, do: %{"body" => if(is_map(body), do: body, else: %{"stringValue" => body})}
    JSON.encode!(%{"resourceLogs" => [%{"resource" => %{"attributes" => attributes}, "scopeLogs" => [%{"logRecords" => records}]}]})
  end

  # The Collector exports parsed Tetragon maps as OTLP AnyValue, including
  # decimal-string intValue fields. Keep the same native identities as JSON.
  defp otlp_value(v) when is_integer(v), do: %{"intValue" => Integer.to_string(v)}
  defp otlp_value(v) when is_binary(v), do: %{"stringValue" => v}
  defp otlp_value(v) when is_map(v), do: %{"kvlistValue" => %{"values" => for({k, x} <- v, do: %{"key" => k, "value" => otlp_value(x)})}}

  defp linux(op, extra \\ %{}, overrides \\ %{}) do
    process = Map.merge(%{"uid" => 1000, "pid" => 999, "exec_id" => "native-execution", "parent_exec_id" => "parent",
      "binary" => "/usr/bin/git", "cwd" => "/home/home/projects/repo", "arguments" => "private-marker",
      "ns" => %{"pid" => %{"inum" => 401}, "mnt" => %{"inum" => 402}}}, overrides)
    JSON.encode!(%{"time" => @time, "node_name" => @node, op => Map.merge(%{"process" => process}, extra)})
  end

  test "Sysmon and audit originals are independently scoped and sanitized" do
    assert H.WorkstationTarget.valid?(@win["kind"], @win["target"])
    assert {:ok, [start]} = H.NativeProcess.decode(packet([sysmon()]), @win, 4)
    assert %{"operation" => "start", "directory" => "Repo", "executable" => "git.exe", "pid" => 42} = start["fields"]
    refute JSON.encode!(start) =~ "private-marker"
    assert {:ok, []} = H.NativeProcess.decode(packet([sysmon(%{"User" => "test\\other"})]), @win, 4)
    for identity <- [nil, "", "-", "no-domain", "test\\", "\\owner", "test\\bad?name", "test\\ "] do
      assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([sysmon(%{"User" => identity})]), @win, 4)
    end
    assert {:ok, [outside]} = H.NativeProcess.decode(packet([sysmon(%{"CurrentDirectory" => "C:/projects-other"})]), @win, 4)
    refute Map.has_key?(outside["fields"], "directory")
    ending = xml(5, %{"User" => "test\\owner", "Image" => "C:/Tools/git.exe", "ProcessId" => "42", "ProcessGuid" => @guid})
    assert {:ok, [stop]} = H.NativeProcess.decode(packet([ending]), @win, 4)
    assert stop["fields"]["execution"] == start["fields"]["execution"]
    refute Map.has_key?(stop["fields"], "exit_code")
    audit = xml(4689, %{"SubjectUserSid" => @sid, "ProcessName" => "C:/Tools/git.exe", "ProcessId" => "0x2a", "Status" => "0x25"}, "Security", "Microsoft-Windows-Security-Auditing")
    assert {:ok, [status]} = H.NativeProcess.decode(packet([audit]), @win, 4)
    assert %{"operation" => "exit_status", "exit_code" => 37, "pid" => 42} = status["fields"]
    refute Map.has_key?(status["fields"], "execution")
    assert status["fields"]["image"] == start["fields"]["image"]
    assert {:ok, []} = H.NativeProcess.decode(packet([String.replace(audit, @sid, "S-1-5-18")]), @win, 4)
    for identity <- ["", "-", "S-1-5-nope", "S-1-5-4294967296", "S-1-0-0"] do
      assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([String.replace(audit, @sid, identity)]), @win, 4)
    end
    missing_sid = String.replace(audit, "<Data Name='SubjectUserSid'>#{@sid}</Data>", "")
    assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([missing_sid]), @win, 4)
    canonical_items(@win, [start, outside, stop, status])
    assert {:error, _} = H.NativeProcess.native_xml("<!DOCTYPE Event [<!ENTITY x SYSTEM 'file:///secret'>]>" <> sysmon())
    assert {:ok, [^start, %{"gap" => "incomplete"}, ^start]} =
      H.NativeProcess.decode(packet([sysmon(), "malformed", sysmon()]), @win, 4)
    assert {:error, _} = H.NativeProcess.decode(packet(List.duplicate(sysmon(), 5)), @win, 4)
  end

  test "Tetragon requires the enrolled uid, root and independent namespace evidence" do
    assert H.WorkstationTarget.valid?(@linux["kind"], @linux["target"])
    assert {:ok, [start]} = H.NativeProcess.decode(packet([linux("process_exec")], @attrs), @linux, 4)
    assert %{"platform" => "wsl", "operation" => "start", "directory" => "repo"} = start["fields"]
    assert {:ok, [^start]} = H.NativeProcess.decode(packet([linux("process_exec") |> JSON.decode!() |> otlp_value()], @attrs), @linux, 4)
    refute JSON.encode!(start) =~ "private-marker"
    assert {:ok, [exit]} = H.NativeProcess.decode(packet([linux("process_exit", %{"status" => 37})], @attrs), @linux, 4)
    assert exit["fields"]["exit_code"] == 37
    assert exit["fields"]["execution"] == start["fields"]["execution"]
    other_boot = linux("process_exec") |> String.replace(@node, "01234567-0123-0123-0123-0123456789ac_401_402")
    assert {:ok, [other]} = H.NativeProcess.decode(packet([other_boot], @attrs), @linux, 4)
    refute other["id"] == start["id"]
    refute other["fields"]["execution"] == start["fields"]["execution"]
    bad_node = linux("process_exec") |> String.replace(@node, "missing-epoch")
    assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([bad_node], @attrs), @linux, 4)
    assert {:ok, [%{"gap" => "incomplete"}, ^start]} =
      H.NativeProcess.decode(packet(["jarvis:incomplete", linux("process_exec")], @attrs), @linux, 4)
    assert {:ok, [zero]} = H.NativeProcess.decode(packet([linux("process_exit")], @attrs), @linux, 4)
    assert zero["fields"]["exit_code"] == 0
    assert {:ok, [signal]} = H.NativeProcess.decode(packet([linux("process_exit", %{"signal" => "SIGTERM", "status" => 15})], @attrs), @linux, 4)
    assert signal["fields"]["signal"] == "SIGTERM"
    refute Map.has_key?(signal["fields"], "exit_code")
    for overrides <- [%{"uid" => 0}, %{"uid" => 1001}, %{"cwd" => "/home/home/projects-other"}, %{"cwd" => "/"}] do
      assert {:ok, []} = H.NativeProcess.decode(packet([linux("process_exec", %{}, overrides)], @attrs), @linux, 4)
    end

    for overrides <- [
          %{"uid" => nil}, %{"uid" => -1}, %{"uid" => "1000"}, %{"uid" => 4_294_967_296},
          %{"pid" => 0}, %{"pid" => nil}, %{"ns" => %{}}, %{"ns" => "not-a-map"},
          %{"ns" => %{"pid" => %{"inum" => 999}, "mnt" => %{"inum" => 402}}},
          %{"cwd" => nil}, %{"cwd" => ""}, %{"cwd" => "relative/path"},
          %{"cwd" => "/home/home/projects/../private"}, %{"cwd" => "/other/../private"},
          %{"cwd" => "/other//private"}, %{"cwd" => "/other/./private"},
          %{"uid" => 0, "ns" => %{}, "cwd" => "/outside"},
          %{"uid" => 1001, "cwd" => "relative"}
        ] do
      assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([linux("process_exec", %{}, overrides)], @attrs), @linux, 4)
    end
    for attrs <- [%{}, %{"jarvis.distribution" => "other-distro"}] do
      assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([linux("process_exec")], attrs), @linux, 4)
    end

    malformed = linux("process_exit", %{"signal" => "private-invalid-signal"})
    assert {:ok, [^start, %{"gap" => "incomplete"}, ^exit]} =
      H.NativeProcess.decode(packet([linux("process_exec"), malformed, linux("process_exit", %{"status" => 37})], @attrs), @linux, 4)
    assert {:ok, [%{"gap" => "incomplete"}]} = H.NativeProcess.decode(packet([linux("process_exec", %{}, %{"binary" => "/usr/bin/"})], @attrs), @linux, 4)
    canonical_items(@linux, [start, exit, other, zero, signal])

    {[d], grants, _} = H.ContinuousSources.enrollment([@linux])
    spec = grants[d.stream].capture
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert {:ok, %{items: [first, %EvidenceIdentity.Gap{reason: "incomplete", count: nil}, last], last: 3}} =
      H.WorkstationPage.build(d.stream, spec, cursor, [start, %{"gap" => "incomplete"}, exit], "source_utc")
    assert {:ok, %{items: [^last, ^first], first: 10}} =
      H.WorkstationPage.build(d.stream, spec, %{cursor | next_seq: 10}, [exit, start], "source_utc")
  end

  defp canonical_items(selection, events) do
    {[d], grants, _} = H.ContinuousSources.enrollment([selection])
    spec = grants[d.stream].capture
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert {:ok, %{items: items}} = H.WorkstationPage.build(d.stream, spec, cursor, events, "source_utc")
    for item <- items do
      assert SourceItem.valid?(item, spec)
      assert {:ok, _} = EvidenceIdentity.item(<<1::256>>, "desktop", selection["id"], item)
    end
  end

  test "native originals retain identity at a different delivery position" do
    {[d], grants, _} = H.ContinuousSources.enrollment([@win])
    spec = grants[d.stream].capture
    assert {:ok, events} = H.NativeProcess.decode(packet([sysmon()]), @win, 4)
    first = %{generation: 1, next_seq: 1, checkpoint: nil}
    next = %{generation: 2, next_seq: 10, checkpoint: <<0::256>>}
    assert {:ok, %{items: [original], first: 1}} = H.WorkstationPage.build(d.stream, spec, first, events, "source_utc")
    assert {:ok, %{items: [^original], first: 10}} = H.WorkstationPage.build(d.stream, spec, next, events, "source_utc")
    assert {:ok, many} = H.NativeProcess.decode(packet(List.duplicate(sysmon(), 16)), @win, spec.items)
    assert {:ok, %{items: items, first: 1, last: 16}} = H.WorkstationPage.build(d.stream, spec, first, many, "source_utc")
    assert length(items) == 16
    assert {:ok, _} = EvidenceIdentity.item(<<1::256>>, "desktop", @id, original)
  end

  test "untrusted HTTP requests cannot reach the native process worker" do
    endpoint = "/jarvis/otlp/#{@id}/v1/logs"
    conn = Plug.Test.conn(:post, endpoint, "private-marker") |> H.NativeProcessIngress.call([])
    assert conn.status == 403 and conn.halted
    conn = Plug.Test.conn(:get, endpoint) |> H.NativeProcessIngress.call([])
    assert conn.status == 403 and conn.halted
  end
end
