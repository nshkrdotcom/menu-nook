defmodule NookDesktop.JarvisCollectionOverviewTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.CollectionOverview
  test "collection status reflects BEAM authority and missing counts are not zero" do
    status = %{phase: :armed, host_paused: false, interpret: false, memory: false}
    key = {"desktop", "fixture", "windows-files"}
    targets = %{key => %{"root" => "C:/projects"}}
    html = IO.iodata_to_binary(CollectionOverview.render(status, targets, %{}))
    assert html =~ "Admission armed"
    assert html =~ "Saved counts unavailable"
    refute html =~ "native replay"
  end

  test "a target state is not evidence of the service stop or start" do
    alias NookDesktop.JarvisHost.CollectionControl
    units = ["jarvis-collection.target", "jarvis-files-example.service"]
    target = "Id=jarvis-collection.target\nLoadState=loaded\nActiveState=inactive\nSubState=dead\n"
    service = "Id=jarvis-files-example.service\nLoadState=loaded\nActiveState=inactive\nSubState=dead\nMainPID=0\nControlPID=0\n"
    refute CollectionControl.units_match?(target, units, :stopped)
    assert CollectionControl.units_match?(target <> "\n" <> service, units, :stopped)
    assert CollectionControl.units_match?(String.replace(target <> "\n" <> service, "\n", "\r\r\n"), units, :stopped)
    refute CollectionControl.units_match?(target <> "\n" <> String.replace(service, "LoadState=loaded", "LoadState=not-found"), units, :stopped)
    refute CollectionControl.units_match?(target <> "\n" <> service <> "\n" <> service, units, :stopped)
    refute CollectionControl.units_match?(<<0, 255>>, units, :stopped)
    refute CollectionControl.units_match?(target <> "\n" <> String.replace(service, "MainPID=0", "MainPID=15"), units, :stopped)
    active = (target <> "\n" <> service) |> String.replace("ActiveState=inactive", "ActiveState=active") |> String.replace("SubState=dead", "SubState=active")
    refute CollectionControl.units_match?(active, units, :active)
  end
end
