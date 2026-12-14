defmodule NookDesktop.DashboardRouter do
  @moduledoc "Routes for the in-memory Desktop Lab feed."
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:protect_from_forgery)

    plug(:put_secure_browser_headers, %{
      "cache-control" => "no-store",
      "content-security-policy" =>
        "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; " <>
          "connect-src 'self' ws://127.0.0.1:*; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
    })

    plug(:put_root_layout, html: {NookDesktop.DashboardLayout, :root})
  end

  scope "/" do
    pipe_through(:browser)
    live("/", NookDesktop.DashboardLive)
    if Mix.target() == :host do
      live("/activity-lab", NookDesktop.ActivityLabLive)
    end
  end
end
