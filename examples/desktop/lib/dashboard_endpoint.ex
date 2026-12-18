defmodule NookDesktop.DashboardEndpoint do
  @moduledoc "Loopback HTTP endpoint for Desktop Lab."
  use Phoenix.Endpoint, otp_app: :nook_desktop

  @session [
    store: :cookie,
    key: "_nook_desktop",
    signing_salt: "desktop-cookie",
    same_site: "Strict"
  ]

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session]],
    longpoll: false
  )

  plug(:require_loopback_host)

  plug(Plug.Static,
    at: "/",
    from: :nook_desktop,
    only: ~w(favicon.ico favicon.svg apple-touch-icon.png)
  )

  plug(Plug.Static, at: "/assets", from: :phoenix, only: ~w(phoenix.js))
  plug(Plug.Static, at: "/assets", from: :phoenix_live_view, only: ~w(phoenix_live_view.js))

  plug(Plug.Static,
    at: "/assets",
    from: :nook_desktop,
    only: ~w(dashboard.css dashboard.js jarvis.css)
  )

  plug(Plug.Session, @session)

  if Mix.target() == :host do
    plug(NookDesktop.JarvisHost.NativeProcessIngress)
    plug(NookDesktop.JarvisHost.Console)
  end

  plug(NookDesktop.DashboardRouter)

  defp require_loopback_host(%{host: "127.0.0.1"} = conn, _opts), do: conn

  defp require_loopback_host(%{host: "localhost", method: method} = conn, _opts)
       when method in ["GET", "HEAD"] do
    port = config(:url)[:port]
    path = if conn.request_path in ["/jarvis"], do: conn.request_path, else: "/"

    conn
    |> put_resp_header("location", "http://127.0.0.1:#{port}#{path}")
    |> send_resp(307, "")
    |> halt()
  end

  defp require_loopback_host(conn, _opts), do: conn |> send_resp(400, "Invalid host") |> halt()
end
