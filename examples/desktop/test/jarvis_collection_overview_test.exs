defmodule NookDesktop.JarvisCollectionOverviewTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.CollectionOverview
  test "collection status reflects BEAM authority and missing counts are not zero" do
    status = %{phase: :armed, host_paused: false, interpret: false, memory: false}
    key = {"desktop", "fixture", "windows-files"}
    targets = %{key => %{"root" => "C:/projects"}}
    html = IO.iodata_to_binary(CollectionOverview.render(status, targets, %{}))
    assert html =~ "Collection active"
    assert html =~ "Saved counts unavailable"
    refute html =~ "native replay"
  end
end
