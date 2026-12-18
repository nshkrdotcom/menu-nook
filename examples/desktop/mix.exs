defmodule NookDesktop.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/nshkrdotcom/menu-nook"

  def project do
    [
      app: :nook_desktop,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: source_paths(Mix.target()),
      test_pattern: test_pattern(Mix.target()),
      description:
        "Desktop Lab reference provider and Phoenix LiveView telemetry dashboard for Menu Nook.",
      aliases: [test: "test --no-start"],
      package: package(),
      docs: docs(),
      deps: deps()
    ]
  end

  def application, do: [mod: {NookDesktop, []}, extra_applications: [:logger, :crypto] ++ if(Mix.target() == :host, do: [:xmerl], else: [])]

  # Only the paired build supplies the private journal runtime.
  defp source_paths(:generic), do: Path.wildcard("lib/{nook_desktop,dashboard_*,capture_*}.ex")
  defp source_paths(:host), do: ["lib"]

  defp test_pattern(:generic), do: "{capture_*,generic}_test.exs"
  defp test_pattern(:host), do: "*_test.exs"

  defp deps do
    [
      {:nook_provider, path: "../../sdk/provider"},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_live_view, "~> 1.2.17"},
      {:phoenix_html, "~> 4.0"},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ] ++ jarvis_deps()
  end

  defp jarvis_deps do
    case Mix.target() do
      :host ->
        [
          {:jarvis, path: "vendor/jarvis"},
          {:telemetry, "1.4.3"},
          {:exqlite, "0.44.0"},
          {:ollixir, "0.2.1"},
          {:req, "0.7.5"},
          {:gen_lsp, "0.11.4"}
        ]

      :generic ->
        []

      target ->
        Mix.raise("Unsupported desktop target #{inspect(target)}")
    end
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib config priv assets mix.exs README.md LICENSE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      logo: "assets/nook_desktop.svg",
      assets: %{"assets" => "assets"},
      source_url: @source_url,
      source_ref: "main",
      extras: [
        "README.md": [title: "Overview"],
        "CHANGELOG.md": [title: "Changelog"],
        LICENSE: [title: "License"]
      ],
      groups_for_modules: [
        Application: [NookDesktop],
        "Capture & Store": [NookDesktop.CaptureEvent, NookDesktop.CaptureStore],
        "LiveView Dashboard": [
          NookDesktop.DashboardEndpoint,
          NookDesktop.DashboardRouter,
          NookDesktop.DashboardLayout,
          NookDesktop.DashboardLive
        ]
      ]
    ]
  end
end
