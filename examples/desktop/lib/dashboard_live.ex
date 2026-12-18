defmodule NookDesktop.DashboardLive do
  use Phoenix.LiveView, layout: false
  @paired Mix.target() == :host
  @impl true
  def mount(_, _, socket), do: {:ok, assign(socket, :paired, @paired)}
  @impl true
  def render(assigns) do
    ~H"""
    <main><h1>Menu Nook provider</h1><p>BEAM provider running.</p>
    <p :if={@paired}><a href="/jarvis">Open Jarvis</a></p></main>
    """
  end
end
