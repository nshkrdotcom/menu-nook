defmodule NookDesktop.JarvisProfileSettingsTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.JournalProfile

  test "service selection and purpose enrollment are independent" do
    stream = {"desktop", "native", "measured"}

    config =
      JournalProfile.configured(
        %{dir: "/fixture", helper: nil, model: nil, models: [], qualified_models: []},
        %{}
      )

    assert %{saved_read: false, interpret_granted: false, project: false} =
             config.live_grants[stream]

    {_, grants} =
      JournalProfile.source_purposes(config.descriptors, config.live_grants, [
        %{"stream" => Tuple.to_list(stream), "purposes" => ["saved_read"]}
      ])

    assert %{saved_read: true, interpret_granted: false, project: false} = grants[stream]
  end
end
