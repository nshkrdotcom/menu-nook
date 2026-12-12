defmodule NookDesktop.JarvisHost.Hindsight do
  @moduledoc "Protected host credential provisioning; the portable protocol is owned by Jarvis."
  alias NookDesktop.JarvisHost, as: H

  def execute(config, job) do
    case H.PrivateFiles.read(config, config.dir, "memory-key") do
      {:ok, key} ->
        Jarvis.Cognition.Hindsight.execute(key, config, job)

      _ ->
        :unavailable
    end
  end
end
