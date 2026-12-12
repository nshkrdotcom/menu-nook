defmodule NookDesktop.JarvisHost.PrivateFiles do
  @moduledoc "Bounded protected selectors and read-back publication."
  alias NookDesktop.JarvisHost, as: H
  import Bitwise, only: [band: 2]
  @max 65_536

  def read(config, root, selector) do
    with {:ok, path} <- path(root, selector) do
      case :os.type() do
        {:win32, _} ->
          H.Process.run(config.helper, ["--jarvis-private-read", root, selector], timeout: 2_000)

        _ ->
          local_read(path)
      end
    end
  end

  def write(config, root, selector, bytes)
      when is_binary(bytes) and byte_size(bytes) in 1..@max and
             selector not in ["profile", "memory-key"] do
    with {:ok, path} <- path(root, selector) do
      case :os.type() do
        {:win32, _} ->
          case H.Process.run(config.helper, ["--jarvis-private-write", root, selector],
                 input: Integer.to_string(byte_size(bytes)) <> "\n" <> bytes,
                 timeout: 3_000
               ) do
            {:ok, ^bytes} -> :ok
            _ -> {:error, :publication_uncertain}
          end

        _ ->
          local_write(path, selector, bytes)
      end
    end
  end

  def path(root, selector) do
    name =
      case selector do
        "manifest" ->
          "journal-profile.json"

        "backup-manifest" ->
          "backup.json"

        "backup-settings" ->
          "settings.json"

        "backup-locators" ->
          "locators.json"

        "identity" ->
          "identity.key"

        "guard" ->
          "guard.json"

        "profile" ->
          "profile.json"

        "memory-key" ->
          "hindsight.key"

        "editor-" <> id ->
          if Regex.match?(~r/\A[0-9a-f]{32}\z/, id), do: "delivery/editor-" <> id <> ".page"

        "export-" <> id ->
          if Regex.match?(~r/\A[0-9a-f]{32}\z/, id), do: "imports/" <> id <> ".json"

        digest ->
          if is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
            do: "settings/" <> digest <> ".json"
      end

    if name && Path.type(root) == :absolute,
      do: {:ok, Path.join(root, name)},
      else: {:error, :unsafe_file}
  end

  defp local_read(path) do
    with true <- private_directory?(Path.dirname(path)),
         {:ok, %{type: :regular, links: 1, mode: mode, size: size} = info} <- File.lstat(path),
         true <- band(mode, 0o077) == 0 and size in 1..@max,
         {:ok, bytes} when is_binary(bytes) and byte_size(bytes) == size <-
           File.open(path, [:read, :binary], &IO.binread(&1, @max + 1)),
         {:ok, after_read} <- File.lstat(path),
         true <- Map.drop(info, [:atime]) == Map.drop(after_read, [:atime]) do
      {:ok, bytes}
    else
      _ -> {:error, :unsafe_file}
    end
  end

  defp local_write(path, selector, bytes) do
    temp = path <> ".pending"

    with true <- private_directory?(Path.dirname(path)),
         true <- absent?(path) or (selector == "guard" and match?({:ok, _}, local_read(path))),
         {:ok, file} <- File.open(temp, [:write, :exclusive, :binary]) do
      result =
        try do
          with :ok <- File.chmod(temp, 0o600),
               :ok <- IO.binwrite(file, bytes),
               do: :file.sync(file)
        after
          File.close(file)
        end

      with :ok <- result,
           :ok <- File.rename(temp, path),
           {:ok, ^bytes} <- local_read(path),
           do: :ok
    else
      _ -> {:error, :publication_uncertain}
    end
  end

  def absent?(path), do: File.lstat(path) == {:error, :enoent}

  defp private_directory?(path) do
    match?({:ok, %{type: :directory, mode: mode}} when band(mode, 0o077) == 0, File.lstat(path))
  end
end
