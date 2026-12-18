defmodule NookDesktop.JarvisExplorerExclusionTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.WorkstationTarget

  test "Explorer is not an enrolled acquisition target" do
    refute WorkstationTarget.valid?("explorer", %{
      "environment" => "windows",
      "application" => "explorer.exe",
      "occurrence" => "00000001-0000000000000001-0000000000000001-0000000000000001"
    })

    assert WorkstationTarget.valid?("notepad", %{
      "environment" => "windows",
      "application" => "notepad.exe",
      "occurrence" => "00000001-0000000000000001-0000000000000001-0000000000000001"
    })
  end
end
