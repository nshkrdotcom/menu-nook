defmodule NookStatus.MixProject do
  use Mix.Project

  def project do
    [
      app: :nook_status,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:nook_provider, path: "../../sdk/provider"}]
    ]
  end

  def application, do: [mod: {NookStatus, []}]
end
