defmodule NookDesktop.JarvisHost.ProfileStorage do
  @moduledoc "Measure storage on the profile volume, respecting user quotas."
  alias NookDesktop.JarvisHost, as: H

  alias Jarvis.Contracts.ProfileLimits

  def parse(fields) when is_map(fields) do
    limits = Map.new(ProfileLimits.bounds(), fn {key, _} -> {key, decimal(fields[key])} end)
    if ProfileLimits.valid?(limits), do: {:ok, limits}, else: {:error, :invalid_settings}
  end

  defp decimal(text) when is_binary(text) and byte_size(text) in 1..12 do
    case Integer.parse(text) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp decimal(_), do: nil

  def review(config, journal) do
    with {:ok, usage} <- Jarvis.Journal.Budget.status(journal),
         {:ok, free} <- journal.available_bytes.(),
         {:ok, bytes} <- H.PrivateFiles.read(config, config.dir, "manifest"),
         {:ok, manifest} <- JSON.decode(bytes) do
      path = H.Backup.active_path(config, manifest, journal.store)

      {:ok,
       %{
         revision: journal.revision,
         limits: journal.limits,
         usage: usage,
         available: free,
         database: file_size(path),
         wal: file_size(path <> "-wal"),
         backups: backup_size(config.dir)
       }}
    end
  end

  defp file_size(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: bytes}} -> bytes
      {:error, :enoent} -> 0
      _ -> :unknown
    end
  end

  # Only count managed files. Never follow links or descend into unrelated directories.
  defp backup_size(dir) do
    root = Path.join(dir, "backups")

    with {:ok, %{type: :directory}} <- File.lstat(root),
         {:ok, entries} when length(entries) <= 256 <- File.ls(root) do
      Enum.reduce_while(entries, 0, &add_snapshot(root, &1, &2))
    else
      _ -> :unknown
    end
  end

  defp add_snapshot(root, name, total) do
    case snapshot_bytes(root, name) do
      bytes when is_integer(bytes) -> {:cont, total + bytes}
      _ -> {:halt, :unknown}
    end
  end

  defp snapshot_bytes(root, name) do
    path = Path.join(root, name)

    with true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, name),
         {:ok, %{type: :directory}} <- File.lstat(path),
         {:ok, files} when length(files) <= 16 <- File.ls(path),
         sizes = Enum.map(files, &file_size(Path.join(path, &1))),
         true <- Enum.all?(sizes, &is_integer/1) do
      Enum.sum(sizes)
    else
      _ -> :unknown
    end
  end
end
