defmodule Nook.Provider.MixProject do
  use Mix.Project

  def project do
    [app: :nook_provider, version: "0.1.0", elixir: "~> 1.18", deps: [{:bandit, "~> 1.10"}]]
  end

  def application, do: [extra_applications: [:crypto]]
end
