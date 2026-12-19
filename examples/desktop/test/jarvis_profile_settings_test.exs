defmodule NookDesktop.JarvisProfileSettingsTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.JournalProfile

  test "estimated growth reports byte pressure" do
    alias NookDesktop.JarvisHost.ProfileStorage
    assert ProfileStorage.forecast(:unknown) =~ "unknown"
    estimate = %{bytes_per_hour: 2048, seconds_to_cap: 7200, limiting: :capacity}
    report = ProfileStorage.forecast(estimate)
    assert report =~ "2048 net bytes per recording hour"
    assert report =~ "2 h"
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
               ProfileStorage.parse(Map.put(params, "metadata_bytes", value))
    end
  end

  test "source purposes remain explicit and no native source is implicit" do
    id = String.duplicate("a", 32)
    selection = %{"kind" => "ubuntu-files", "id" => id, "binding" => id,
      "target" => %{"environment" => "wsl", "distribution" => "fixture", "root" => "/home/fixture/project"}}
    config = %{dir: "/fixture", helper: nil, model: nil, models: [], structured_models: []}
    profile = JournalProfile.configured(config, %{"continuous_sources" => [selection]})
    key = {"desktop", id, "ubuntu-files"}
    assert Map.keys(profile.sources) == [key]
    assert profile.context_route == nil
    refute profile.live_grants[key].interpret_granted
    refute profile.live_grants[key].saved_read
    [descriptor] = profile.descriptors
    refute Jarvis.Core.SourceItem.allowed?(descriptor, "index")
    refute Jarvis.Journal.Evidence.stream_allowed?(descriptor, profile.live_grants[key], "search")

    selected = %{"stream" => Tuple.to_list(key), "purposes" => ["answer"]}
    explicit = JournalProfile.configured(config, %{"continuous_sources" => [selection], "source_purposes" => [selected]})
    [descriptor] = explicit.descriptors
    assert Jarvis.Core.SourceItem.allowed?(descriptor, "index")
    assert Jarvis.Journal.Evidence.stream_allowed?(descriptor, explicit.live_grants[key], "search")
    refute Jarvis.Journal.Evidence.stream_allowed?(descriptor, explicit.live_grants[key], "interpret")
    refute explicit.live_grants[key].saved_read
    refute Map.has_key?(explicit.live_grants[key], :interpret)
    assert_raise MatchError, fn -> JournalProfile.configured(config, %{}) end
  end
end
