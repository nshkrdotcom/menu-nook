defmodule NookDesktop.JarvisHost.Work do
  @moduledoc """
  One explicitly granted, bounded Windows work resource. Reads are performed by
  the existing native helper and scanner, never by the model or native poll.
  A pin and foreground alias do not establish document focus or user intent.
  """
  alias NookDesktop.JarvisHost, as: H

  @apps ~w(code notepad devenv)
  @extensions ~w(.ex .exs .c .h .md .txt .py .js .ts)
  @max_bytes 2_048
  @interval_ms 10_000

  def interval_ms, do: @interval_ms
  def valid_grant?(nil), do: true

  def valid_grant?(%{"project_id" => project, "application" => app, "resource" => path,
        "retain" => true, "local_inference" => true} = grant) do
    map_size(grant) == 5 and H.Wire.id?(project) and app in @apps and safe_relative?(path)
  end

  def valid_grant?(_), do: false

  def safe_relative?(path) when is_binary(path) and byte_size(path) in 1..128 do
    String.valid?(path) and Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.\/-]*\z/, path) and
      String.downcase(Path.extname(path)) in @extensions and
      Enum.all?(String.split(path, "/"), fn part ->
        part != "" and not String.starts_with?(part, ".") and not String.ends_with?(part, ".") and
          not Regex.match?(~r/\A(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|\z)/i, part) and
          not Regex.match?(~r/(credential|secret|password|token|private|\.env|keyring|id_rsa|id_ed25519|config)/i, part)
      end)
  end

  def safe_relative?(_), do: false

  # Defense in depth. An explicit non-sensitive file grant is still necessary;
  # pattern checks cannot prove that source contains no private material.
  def safe_text?(text) when is_binary(text) and byte_size(text) in 1..@max_bytes do
    String.valid?(text) and not Regex.match?(~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, text) and
      not Regex.match?(~r/(-----BEGIN[^\r\n]*PRIVATE KEY|password|passwd|credential|api[_-]?key|access[_-]?token|secret|authorization|bearer\s|github_pat_|gh[pousr]_|sk-[A-Za-z0-9])/i, text)
  end

  def safe_text?(_), do: false

  def sample(grant, text, scan) do
    if not is_nil(grant) and valid_grant?(grant) and safe_text?(text) do
      resource = grant["resource"]
      {:ok, %{"application" => grant["application"],
        "resource_id" => hash(grant["project_id"] <> ":" <> String.downcase(resource)),
        "label" => resource, "revision" => hash(text), "text" => text, "scan" => scan}}
    else
      {:error, :resource_withheld}
    end
  end

  # This is a scheduled observation under the exact grant, not a model-initiated
  # capability. Its evidence is admitted only after another native poll proves
  # the binding is still authorized. Scan and read are separate observations.
  def acquire(grant, registry) do
    Process.flag(:sensitive, true)
    with true <- not is_nil(grant) and valid_grant?(grant),
         project = grant["project_id"],
         {:ok, root, %{helper: helper} = config} <- GenServer.call(registry, {:lookup, project}, 2_000),
         true <- is_binary(helper),
         {:ok, before} <- read(helper, root, grant["resource"]),
         true <- safe_text?(before),
         {:ok, facts} <- H.Scanner.scan(project, nil, registry),
         {:ok, after_scan} <- read(helper, root, grant["resource"]),
         true <- before == after_scan,
         {:ok, ^root, ^config} <- GenServer.call(registry, {:lookup, project}, 2_000) do
      sample(grant, after_scan, facts)
    else
      _ -> {:error, :resource_or_scan_unavailable}
    end
  rescue
    _ -> {:error, :resource_or_scan_unavailable}
  catch
    :exit, _ -> {:error, :resource_or_scan_unavailable}
  end

  defp read(helper, root, relative), do: H.Process.run(helper, ["--jarvis-work-read", root, relative], timeout: 3_000)
  defp hash(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)
end
