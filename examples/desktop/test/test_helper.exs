ExUnit.start(exclude: [:live, :slow, :hindsight])
{:ok, _} = Application.ensure_all_started(:phoenix)

if Mix.target() == :host do
  defmodule NookDesktop.ControlFixture do
    alias NookDesktop.JarvisHost, as: H

    def desktop(session \\ H.Session) do
      frame = %{boot: H.id(), state: :disarmed, epoch: 1}
      :ok = H.Session.observe(session, frame, nil)
      {:ok, browser, _} = H.Session.open(session)
      {:ok, browser}
    end

  end
end
