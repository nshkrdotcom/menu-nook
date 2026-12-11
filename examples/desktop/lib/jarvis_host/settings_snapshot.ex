defmodule NookDesktop.JarvisHost.SettingsSnapshot do
  @moduledoc """
  Read the immutable snapshot selected by the locked journal's revision and
  raw SHA-256. ProfileOwner supplies a protected bounded reader and the
  release's closed settings validator. This call has no activation side effects.
  """
  @max_bytes 65_536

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
