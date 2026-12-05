defmodule NookDesktop.DashboardLayout do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>Desktop Capture · Menu Nook</title>
        <link rel="stylesheet" href="/assets/dashboard.css" />
        <script defer src="/assets/phoenix.js"></script>
        <script defer src="/assets/phoenix_live_view.js"></script>
        <script defer src="/assets/dashboard.js"></script>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end
end
