defmodule NookDesktop.BuildTargetTest do
  use ExUnit.Case, async: true

  test "only the paired application contains the private profile and console" do
    paired = Mix.target() == :host

    for module <- [
          Jarvis.ProfileGate,
          NookDesktop.JarvisHost.Console,
          NookDesktop.JarvisHost.ProfileOwner
        ] do
      assert Code.ensure_loaded?(module) == paired
    end
  end
end
