defmodule NookDesktop.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/nshkrdotcom/menu-nook"

  def project do
    [
      app: :nook_desktop,
      version: @version,
      elixir: "~> 1.18",
      description:
        "Desktop Lab reference provider and Phoenix LiveView telemetry dashboard for Menu Nook.",
      aliases: [test: "test --no-start"],
      package: package(),
      docs: docs(),
      deps: deps()
    ]
  end

  def application, do: [mod: {NookDesktop, []}, extra_applications: [:logger, :crypto]]

  defp deps do
    [
      {:nook_provider, path: "../../sdk/provider"},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_live_view, "~> 1.1.0"},
      {:phoenix_html, "~> 4.0"},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ] ++ jarvis_deps()
  end

  defp jarvis_deps do
    path = System.get_env("NOOK_JARVIS_APP_PATH")
    ref = System.get_env("NOOK_JARVIS_GIT_REF")

    dep = case {path, ref} do
      {nil, nil} -> nil
      {path, nil} -> {:jarvis, path: Path.expand(path)}
      {nil, ref} ->
        unless Regex.match?(~r/\A[0-9a-f]{40}\z/, ref), do: raise("NOOK_JARVIS_GIT_REF must be an exact commit SHA")
        {:jarvis, git: "https://github.com/nshkrdotcom/jarvis.git", ref: ref, subdir: "apps/jarvis"}
      _ -> raise("Select either NOOK_JARVIS_APP_PATH or NOOK_JARVIS_GIT_REF")
    end

    if dep, do: [dep, {:exqlite, "0.40.0"}, {:ollixir, "0.2.1"}], else: []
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
