defmodule NookDesktop.JarvisHost.CollectionControl do
  @moduledoc "Explicit owner maintenance and native systemd lifecycle. No collector or polling."
  alias NookDesktop.JarvisHost, as: H
  @pause "guest-collection.paused"
  @native "native-collection.json"

  def configured?(%{dir: dir}), do: paused?(%{dir: dir}) or not H.PrivateFiles.absent?(Path.join(dir, @native))
  def configured?(_), do: false
  def paused?(%{dir: dir}), do: not H.PrivateFiles.absent?(Path.join(dir, @pause))
  def paused?(_), do: false

  def pause(%{dir: dir} = config) do
    if configured?(config) do
      with :ok <- mark(dir), do: service(config, "stop")
    else
      :ok
    end
  end
  def pause(_), do: :ok

  def resume(%{dir: dir} = config) do
    if paused?(config) do
      with :ok <- File.rm(Path.join(dir, @pause)),
           :ok <- service(config, "start") do
        :ok
      else
        _ ->
          mark(dir)
          {:error, :unavailable}
      end
    else
      :ok
    end
  end
  def resume(_), do: :ok

  defp mark(dir) do
    case File.lstat(Path.join(dir, @pause)) do
      {:error, :enoent} -> File.write(Path.join(dir, @pause), "paused\n", [:exclusive, :sync])
      {:ok, %{type: :regular, links: 1}} -> :ok
      _ -> {:error, :unavailable}
    end
  end

  defp service(%{dir: dir}, verb) do
    path = Path.join(dir, @native)
    if H.PrivateFiles.absent?(path) do
      :ok
    else
      with {:ok, %{type: :regular, size: n, links: 1}} when n in 1..1024 <- File.lstat(path),
           {:ok, bytes} <- File.read(path),
           {:ok, %{"distribution" => distro} = doc} <- JSON.decode(bytes),
           true <- map_size(doc) == 1 and is_binary(distro) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/, distro),
           exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe"),
           {:ok, _} <- H.Process.run(exe, ["--distribution", distro, "--user", "root", "--exec",
               "/usr/bin/systemctl", verb, "jarvis-native-process.service"], timeout: 35_000) do
        :ok
      else
        _ -> {:error, :unavailable}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end
end
