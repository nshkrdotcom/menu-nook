defmodule NookDesktop.JarvisHost.PrivateFiles do
  @moduledoc "Bounded protected selectors and read-back publication."
  alias NookDesktop.JarvisHost, as: H
  @max 65_536

  def read(config, root, selector) do
    with {:ok, _} <- path(root, selector) do
      H.Process.run(config.helper, ["--private-read", root, selector], timeout: 2_000)
    end
  end

  def write(config, root, selector, bytes)
      when is_binary(bytes) and byte_size(bytes) in 1..@max and
             selector not in ["profile", "memory-key"] do
    with {:ok, _} <- path(root, selector) do
      publish_windows(config, root, selector, bytes)
    end
  end

  def path(root, selector) do
    resolve_path(file_name(selector), root)
  end

  defp file_name("manifest") do
    "journal-profile.json"
  end

  defp file_name("backup-manifest") do
    "backup.json"
  end

  defp file_name("backup-settings") do
    "settings.json"
  end

  defp file_name("backup-locators") do
    "locators.json"
  end

  defp file_name("identity") do
    "identity.key"
  end

  defp file_name("guard") do
    "guard.json"
  end

  defp file_name("profile") do
    "profile.json"
  end

  defp file_name("memory-key") do
    "hindsight.key"
  end

  defp file_name("publication-" <> id) do
    if Regex.match?(~r/\A[0-9a-f]{32}\z/, id), do: "delivery/publication-" <> id <> ".page"
  end

  defp file_name(digest) do
    settings_name(digest)
  end

  def absent?(path), do: File.lstat(path) == {:error, :enoent}

  defp publish_windows(config, root, selector, bytes) do
    case H.Process.run(config.helper, ["--private-write", root, selector],
           input: Integer.to_string(byte_size(bytes)) <> "\n" <> bytes,
           timeout: 3_000
         ) do
      {:ok, ^bytes} -> :ok
      _ -> {:error, :publication_uncertain}
    end
  end

  defp settings_name(digest) do
    if is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
      do: "settings/" <> digest <> ".json"
  end

  defp resolve_path(name, root) do
    if name && Path.type(root) == :absolute,
      do: {:ok, Path.join(root, name)},
      else: {:error, :unsafe_file}
  end
end
