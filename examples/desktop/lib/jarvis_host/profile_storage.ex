defmodule NookDesktop.JarvisHost.ProfileStorage do
  @moduledoc "Measure storage on the profile volume, respecting user quotas."
  alias NookDesktop.JarvisHost, as: H

  def available(config) do
    case :os.type() do
      {:win32, _} ->
        case H.Process.run(config.helper, ["--jarvis-profile-space", config.dir], timeout: 2000) do
          {:ok, <<bytes::little-unsigned-64>>} -> {:ok, bytes}
          _ -> {:error, :unavailable}
        end

      _ ->
        with {output, 0} <- System.cmd("df", ["-Pk", config.dir], stderr_to_stdout: true),
             [_, _, _, available | _] <-
               output |> String.split("\n", trim: true) |> List.last() |> String.split(),
             {blocks, ""} when blocks >= 0 <- Integer.parse(available) do
          {:ok, blocks * 1024}
        else
          _ -> {:error, :unavailable}
        end
    end
  rescue
    _ -> {:error, :unavailable}
  end
end
