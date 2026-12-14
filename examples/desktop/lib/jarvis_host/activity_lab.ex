defmodule NookDesktop.JarvisHost.ActivityLab do
  @moduledoc "Paired-only, volatile experiment. Recording is independent of this subtree."
  use Supervisor, restart: :temporary
  alias __MODULE__, as: Lab

  def start_link(config), do: Supervisor.start_link(__MODULE__, config, name: __MODULE__)

  @impl true
  def init(config) do
    Supervisor.init([{Lab.Session, config}, {Lab.ReplayReader, config}, {Lab.Scenario, config}],
      strategy: :rest_for_one, max_restarts: 5, max_seconds: 30)
  end
end
