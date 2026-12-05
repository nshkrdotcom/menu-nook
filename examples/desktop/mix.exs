defmodule NookDesktop.MixProject do
  use Mix.Project

  def project do
    [
      app: :nook_desktop,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:nook_provider, path: "../../sdk/provider"}]
    ]
  end

  def application, do: [mod: {NookDesktop, []}]
end
