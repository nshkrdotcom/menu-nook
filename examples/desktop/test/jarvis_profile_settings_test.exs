defmodule NookDesktop.JarvisProfileSettingsTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.JournalProfile

  test "estimated growth distinguishes holding period from byte pressure" do
    alias NookDesktop.JarvisHost.ProfileStorage
    assert ProfileStorage.forecast(:unknown) =~ "unknown"
    estimate = %{bytes_per_hour: 2048, seconds_to_cap: 7200, limiting: :time}
    report = ProfileStorage.forecast(estimate)
    assert report =~ "2048 net bytes per recording hour"
    assert report =~ "2 h"
    assert report =~ "retention period is shorter"
    soon = ProfileStorage.forecast(%{estimate | seconds_to_cap: 59, limiting: :capacity})
    assert soon =~ "less than a minute"
    refute soon =~ "shorter"
  end

  test "invalid form values cannot silently select defaults or grant permissions" do
    alias NookDesktop.JarvisHost.ProfileStorage
    limits = Jarvis.Contracts.ProfileLimits.defaults()
    params = Map.new(limits, fn {key, value} -> {key, Integer.to_string(value)} end)
    assert {:ok, ^limits} = ProfileStorage.parse(Map.put(params, "project", true))

    for value <- [nil, [], "0", "-1", "123ms", "999999999999999999"] do
      assert {:error, :invalid_settings} =
               ProfileStorage.parse(Map.put(params, "clock_jump_tolerance_us", value))
    end
  end

  test "the selected clock tolerance applies both at approval and later samples" do
    alias NookDesktop.JarvisHost.ExpiryClock
    preview = ExpiryClock.preview(10, 100, 5)
    assert {:error, :clock_uncertain} = ExpiryClock.confirm(preview, 1_000_102, 6, 1_000_000)
    assert {:ok, anchor} = ExpiryClock.confirm(preview, 1_000_101, 6, 1_000_000)
    assert {:ok, 1_000_102} = ExpiryClock.effective(anchor, 10, 0, 1_000_102, 7)
    assert {:ok, 1_000_102} = ExpiryClock.effective(anchor, 10, 1_000_102, 103, 8)
    assert {:ok, 1_000_105} = ExpiryClock.effective(anchor, 1_000_105, 0, 103, 8)
    assert {:ok, 103} = ExpiryClock.effective(anchor, 10, 0, 99, 8)
    assert {:error, :clock_uncertain} = ExpiryClock.effective(anchor, 10, 1_000_102, 1_000_104, 8)
  end

  test "source purposes remain explicit and no native source is implicit" do
    id = String.duplicate("a", 32)
    selection = %{"kind" => "ubuntu-files", "id" => id, "binding" => id,
      "target" => %{"environment" => "wsl", "distribution" => "fixture", "root" => "/home/fixture/project"}}
    config = %{dir: "/fixture", helper: nil, model: nil, models: [], qualified_models: []}
    profile = JournalProfile.configured(config, %{"continuous_sources" => [selection]})
    key = {"desktop", id, "ubuntu-files"}
    assert Map.keys(profile.sources) == [key]
    refute profile.live_grants[key].interpret_granted
    refute profile.live_grants[key].saved_read
    assert_raise MatchError, fn -> JournalProfile.configured(config, %{}) end
  end
end
