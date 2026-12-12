defmodule NookDesktop.JarvisHost.SettingsSnapshot do
  @moduledoc """
  Read the immutable snapshot selected by the locked journal's revision and
  raw SHA-256. ProfileOwner supplies a protected bounded reader and the
  release's closed settings validator. This call has no activation side effects.
  """
  @max_bytes 65_536
  @compile {:no_warn_undefined, Jarvis.Journal}

  def selected(config, journal) do
    with :ok <- Jarvis.Journal.configure(journal.db),
         {:ok, %{revision: revision, digest: digest}} <- Jarvis.Journal.selection(journal),
         read = Map.get(config, :read_snapshot, reader(config)),
         {:ok, _} <- load(journal.profile, revision, digest, read, &validate_selection(&1, journal)) do
      {:ok, Map.merge(journal, %{revision: revision, digest: digest})}
    else
      _ -> {:error, :recovery_required}
    end
  rescue
    _ -> {:error, :recovery_required}
  end

  defp validate_selection(settings, journal) do
    if map_size(settings) == 4 and settings["locator"] == journal.locator and
         settings["stream"] == Tuple.to_list(journal.stream),
       do: :ok,
       else: {:error, :invalid}
  end

  def reader(config) do
    fn name, max ->
      if not Regex.match?(~r/\A[a-f0-9]{64}\.json\z/, name) or max != @max_bytes do
        {:error, :unsafe_file}
      else
        read_file(config, name, max)
      end
    end
  end

  defp read_file(config, name, max) do
      case :os.type() do
        {:win32, _} ->
          digest = Path.rootname(name, ".json")
          NookDesktop.JarvisHost.Process.run(config.helper,
            ["--jarvis-settings-read", config.dir, digest], timeout: 2_000)
        _ ->
          folder = Path.join(config.dir, "settings")
          path = Path.join(folder, name)
          with true <- Path.type(config.dir) == :absolute,
               true <- Enum.all?([config.dir, folder], &private_directory?/1),
               {:ok, %{type: :regular, links: 1, mode: mode, size: size} = info} <- File.lstat(path),
               true <- Bitwise.band(mode, 0o077) == 0 and size in 1..max,
               {:ok, bytes} when is_binary(bytes) and byte_size(bytes) == size <-
                 File.open(path, [:read, :binary], &IO.binread(&1, max + 1)),
               {:ok, after_read} <- File.lstat(path),
               true <- Map.drop(info, [:atime]) == Map.drop(after_read, [:atime]) do
            {:ok, bytes}
          else
            _ -> {:error, :unsafe_file}
          end
      end
  end

  defp private_directory?(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory, mode: mode}} -> Bitwise.band(mode, 0o077) == 0
      _ -> false
    end
  end

  @spec load(
          binary(),
          pos_integer(),
          binary(),
          (binary(), pos_integer() -> {:ok, binary()} | {:error, term()}),
          (map() -> :ok | {:error, term()})
        ) :: {:ok, map()} | {:error, :recovery_required}
  def load(profile_id, revision, <<_::256>> = digest, read_snapshot, validate)
      when is_binary(profile_id) and byte_size(profile_id) > 0 and is_integer(revision) and
             revision in 1..9_223_372_036_854_775_807 and is_function(read_snapshot, 2) and
             is_function(validate, 1) do
    filename = Base.encode16(digest, case: :lower) <> ".json"

    with {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= @max_bytes <-
           read_snapshot.(filename, @max_bytes),
         ^digest <- :crypto.hash(:sha256, bytes),
         true <- String.valid?(bytes),
         {:ok, %{"schema_version" => 1, "profile_id" => ^profile_id} = settings} <-
           JSON.decode(bytes),
         :ok <- validate.(settings) do
      {:ok, %{revision: revision, digest: digest, settings: settings}}
    else
      _ -> {:error, :recovery_required}
    end
  end

  def load(_, _, _, _, _), do: {:error, :recovery_required}
end
