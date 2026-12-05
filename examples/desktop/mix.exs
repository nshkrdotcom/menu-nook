defmodule NookDesktop.MixProject do
  use Mix.Project

  def project do
    [
      app: :nook_desktop,
      version: "0.1.0",
      elixir: "~> 1.18",
      aliases: [test: "test --no-start"],
      deps: [
        {:nook_provider, path: "../../sdk/provider"},
        {:phoenix, "~> 1.8.0"},
        {:phoenix_live_view, "~> 1.1.0"},
        {:phoenix_html, "~> 4.0"}
      ]
    ]
  end

  def application, do: [mod: {NookDesktop, []}]
end
