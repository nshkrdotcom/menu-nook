defmodule NookDesktop.DashboardLive do
  use Phoenix.LiveView, layout: false
  @impl true
  def render(assigns) do
    ~H"""
    <main><h1>Menu Nook provider</h1><p>BEAM provider running.</p></main>
    """
  end
end
