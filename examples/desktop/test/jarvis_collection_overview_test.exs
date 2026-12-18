defmodule NookDesktop.JarvisCollectionOverviewTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.CollectionOverview, as: Overview

  @now 1_800_000_000_000
  @guest {"desktop", "guest-fixture", "ubuntu-files"}
  @ubuntu {"desktop", "ubuntu-process-fixture", "ubuntu-processes"}
  @chrome {"desktop", "browser-fixture", "chrome-navigation"}
  @windows {"desktop", "windows-process-fixture", "windows-processes"}
  @targets %{
    @guest => %{"distribution" => "ubuntu-test", "root" => "/home/test/projects"},
    @ubuntu => %{"distribution" => "ubuntu-test", "root" => "/home/test/projects"},
    @chrome => %{"origin" => "http://127.0.0.1:48732"},
    @windows => %{"account" => "Test <fixture>", "project_root" => "C:/fixture"}
  }

  defp desktop do
    %{
      state: :armed,
      sample_age_ms: 50,
      replay: %{state: :recording, known_lost: 0},
      configured: %{retain: true, interpret: false, memory: false}
    }
  end

  defp status(attrs \\ %{}) do
    Map.merge(%{phase: :armed, host_paused: false}, attrs)
  end

  defp counts do
    %{
      @guest => %{total: 47_040, recent: 24_800, gaps: %{"overflow" => 533}},
      @ubuntu => %{total: 8, recent: 2, gaps: %{}},
      @chrome => %{total: 3, recent: 0, gaps: %{}},
      @windows => %{total: 6, recent: 0, gaps: %{}}
    }
  end

  defp render(status, counts, desktop),
    do: IO.iodata_to_binary(Overview.render(status, @targets, counts, desktop, @now))

  test "plain-language overview exposes recording, limited coverage, actual scopes and recent saves" do
    page = render(status(), counts(), desktop())
    assert page =~ "class='state good'>Recording</p>"
    assert page =~ "Recorder mode"
    assert page =~ "Desktop interpretation: Off"
    assert page =~ "47,057"
    assert page =~ "24,802"
    assert page =~ "Recorded coverage interruptions"
    assert page =~ "http://127.0.0.1:48732"
    assert page =~ "Test &lt;fixture&gt;"
    assert page =~ "<h3>Ubuntu processes</h3>"
    assert page =~ "<strong>2</strong> saved in last 15 min"
    refute page =~ "<fixture>"
    refute page =~ "guest-fixture"
  end

  test "stale and unavailable samples are not displayed as healthy or zero" do
    stale = status()
    page = render(stale, Map.delete(counts(), @guest), %{desktop() | sample_age_ms: 2_001})
    assert page =~ "Desktop status unavailable"
    assert page =~ "No complete total can be shown"
    assert page =~ "Saved counts unavailable"
    refute page =~ "class='state good'"
    refute page =~ "<strong>0</strong><span>Saved originals"
  end

  test "maintenance supersedes recent recording and guest health samples" do
    page = render(status(%{host_paused: true}), %{}, desktop())
    assert page =~ "Maintenance mode"
    assert page =~ "Saved counts are unavailable"
    refute page =~ "class='state good'"
  end

  test "loss and unknown configuration are not confused with assistant readiness" do
    d = %{desktop() | configured: %{}, replay: %{state: :recording, known_lost: 11}}
    page = render(status(), counts(), d)
    assert page =~ "Desktop recording not confirmed"
    assert page =~ "reported lost observations"
    assert page =~ "Desktop interpretation: Unknown"
    refute page =~ "Recorder mode"
  end

  test "timeline labels identify evidence categories without invented actions" do
    assert Overview.event_label("process.events") == "Process lifecycle observation"
    assert Overview.event_label("filesystem.events") == "Filesystem observation"
    assert Overview.event_label("unknown.kind") == "Other retained record"
  end
end
