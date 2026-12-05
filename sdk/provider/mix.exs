defmodule Nook.Provider.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/nshkrdotcom/menu-nook"

  def project do
    [
      app: :nook_provider,
      version: @version,
      elixir: "~> 1.18",
      description: "Decoupled Elixir/OTP provider SDK and Named Pipe capture consumer for Menu Nook.",
      package: package(),
      docs: docs(),
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp deps do
    [
      {:bandit, "~> 1.10"},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib assets mix.exs README.md LICENSE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      logo: "assets/nook_provider.svg",
      assets: %{"assets" => "assets"},
      source_url: @source_url,
      source_ref: "main",
      extras: [
        "README.md": [title: "Overview"],
        "CHANGELOG.md": [title: "Changelog"],
        "LICENSE": [title: "License"]
      ],
      groups_for_modules: [
        "Provider Core": [Nook.Provider, Nook.Provider.Router, Nook.Provider.Socket],
        "Desktop Capture": [Nook.CapturePipe]
      ]
    ]
  end
end
