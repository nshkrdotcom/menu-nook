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

  if match?({:win32, _}, :os.type()) do
    @tag :tmp_dir
    test "provisioned purpose arrays survive PowerShell and select only the granted live route",
         %{tmp_dir: dir} do
      path = Path.join(dir, "purposes.json")
      stream = {"desktop", "native", "live"}
      grants = [%{"stream" => Tuple.to_list(stream), "purposes" => ["interpret"]}]
      File.write!(path, JSON.encode!(grants))
      digest = String.duplicate("a", 64)
      shell = System.find_executable("pwsh") || System.find_executable("powershell")

      {raw, 0} =
        System.cmd(shell, [
          "-NoProfile",
          "-NonInteractive",
          "-File",
          Path.expand("../scripts/jarvis-profile.ps1", __DIR__),
          "-Git",
          "git.exe",
          "-RetainDesktopActivity",
          "-SourcePurposes",
          path,
          "-Model",
          "qwen3:14b",
          "-StructuredReview",
          "-ContextModelDigest",
          digest
        ])

      settings = JSON.decode!(raw)
      assert settings["structured_review"]
      assert settings["source_purposes"] == grants
      assert settings["editors"] == [] and settings["exports"] == []
      config = %{dir: dir, helper: nil, models: ["qwen3:14b"], qualified_models: ["qwen3:14b"]}
      profile = JournalProfile.configured(config, settings)
      assert %{interpret: %{route: %{model_digest: ^digest}}} = profile.live_grants[stream]
      measured = {"desktop", "native", "measured"}
      assert profile.sources[measured].retain_activity
      refute JournalProfile.configured(config, %{}).sources[measured].retain_activity

      assert_raise MatchError, fn ->
        JournalProfile.configured(config, %{"retain_desktop_activity" => "true"})
      end

      refute profile.live_grants[measured][:interpret]
      refute profile.live_grants[stream].project
      refute profile.live_grants[stream].saved_read

      for purpose <- ["project", "saved_read", "answer"] do
        assert_raise MatchError, fn ->
          JournalProfile.configured(config, %{
            "source_purposes" => [
              %{"stream" => Tuple.to_list(stream), "purposes" => [purpose]}
            ]
          })
        end
      end
    end
  end

  test "service selection and purpose enrollment are independent" do
    stream = {"desktop", "native", "measured"}

    config =
      JournalProfile.configured(
        %{dir: "/fixture", helper: nil, model: nil, models: [], qualified_models: []},
        %{}
      )

    live = {"desktop", "native", "live"}

    assert %{live_apply: true, capture: %{locator: :foreground, items: 1}} =
             config.live_grants[live]

    refute Map.has_key?(config.live_grants[live], :retain)
    refute Enum.any?(config.descriptors, &(&1.stream == live))

    assert %{saved_read: false, interpret_granted: false, project: false} =
             config.live_grants[stream]

    {_, grants} =
      JournalProfile.source_purposes(config.descriptors, config.live_grants, [
        %{"stream" => Tuple.to_list(stream), "purposes" => ["saved_read"]}
      ])

    assert %{saved_read: true, interpret_granted: false, project: false} = grants[stream]
  end
end
