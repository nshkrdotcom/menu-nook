defmodule NookDesktop.JarvisHost.ProfileLock do
  @moduledoc "Profile owner holds the native exclusive handle until shutdown."
  def open(%{dir: dir, helper: helper}) do
    case :os.type() do
      {:win32, _} ->
        port =
          Port.open({:spawn_executable, String.to_charlist(helper)}, [
            :binary,
            :exit_status,
            :use_stdio,
            {:args, [~c"--jarvis-profile-lock", String.to_charlist(dir)]}
          ])

        receive do
          {^port, {:data, "LOCKED\n"}} ->
            {:ok, {:port, port}}

          {^port, {:exit_status, _}} ->
            {:error, :locked}

          {^port, {:data, _}} ->
            Port.close(port)
            {:error, :locked}
        after
          2_000 ->
            Port.close(port)
            {:error, :locked}
        end

      _ ->
        path = Path.join(dir, "profile.lock")

        case File.open(path, [:write, :exclusive, :binary]) do
          {:ok, fd} ->
            :ok = File.chmod(path, 0o600)
            {:ok, {:file, fd, path}}

          _ ->
            {:error, :locked}
        end
    end
  rescue
    _ -> {:error, :locked}
  end

  def close({:port, port}) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    _ -> :ok
  end

  def close({:file, fd, path}),
    do:
      (
        File.close(fd)
        File.rm(path)
        :ok
      )

  def close(nil), do: :ok
end
