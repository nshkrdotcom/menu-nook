defmodule NookDesktop.JarvisHost.Hindsight do
  @moduledoc "Protected host credential provisioning; the portable protocol is owned by Jarvis."
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis.Cognition.Hindsight}
  def execute(config, job) do
    with {:ok, key} <- H.PrivateFiles.read(config, config.dir, "memory-key") do
      Jarvis.Cognition.Hindsight.execute(key, config, job)
    else
      _ -> :unavailable
    end
  end
end
