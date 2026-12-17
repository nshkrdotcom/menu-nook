defmodule NookDesktop.JarvisHost.GuestFiles do
  @moduledoc "Drain the independently authorized Linux metadata spool through the existing Journal page path."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation
  @consent "guest-collection.json"
  @pause "guest-collection.paused"
  @epoch "guest-collection.epoch"

  # No new capture grant: opt-in must name the exact protected selection.
  def mode(selection, %{dir: dir}) do
    path = Path.join(dir, @consent)

    case File.lstat(path) do
      {:error, :enoent} ->
        :legacy

      {:ok, %{type: :regular, size: size}} when size in 1..65_536 ->
        with {:ok, data} <- File.read(path),
             true <- byte_size(data) <= 65_536,
             {:ok, %{"version" => 1, "sources" => sources}} when is_list(sources) <-
               JSON.decode(data) do
          cond do
            selection in sources -> :independent
            Enum.any?(sources, &(is_map(&1) and &1["id"] == selection["id"])) -> :unavailable
            true -> :legacy
          end
        else
          _ -> :unavailable
        end

      _ ->
        :unavailable
    end
  end

  def mode(_, _), do: :legacy

  def configured?(%{dir: dir}), do: not H.PrivateFiles.absent?(Path.join(dir, @consent))
  def configured?(_), do: false

  def paused?(%{dir: dir}), do: not H.PrivateFiles.absent?(Path.join(dir, @pause))
  def paused?(_), do: false

  def pause(%{dir: dir} = config) do
    if configured?(config) do
      case File.lstat(Path.join(dir, @pause)) do
        {:error, :enoent} -> File.write(Path.join(dir, @pause), "paused\n", [:exclusive, :sync])
        {:ok, %{type: :regular, links: 1}} -> :ok
        _ -> {:error, :unavailable}
      end
    else
      :ok
    end
  end

  def pause(_), do: :ok

  def resume(%{dir: dir} = config) do
    if configured?(config) and paused?(config) do
      # Rotate the fence before removing the pause. In-flight scans from the
      # previous epoch must never settle across a rapid pause/resume cycle.
      with :ok <- File.write(Path.join(dir, @epoch), H.id() <> "\n", [:sync]),
           :ok <- File.rm(Path.join(dir, @pause)) do
        :ok
      else
        _ -> {:error, :unavailable}
      end
    else
      if paused?(config), do: File.rm(Path.join(dir, @pause)), else: :ok
    end
  end

  def resume(_), do: :ok

  def init(%{"kind" => "ubuntu-files", "target" => %{"watch" => true}} = selection, config) do
    with true <- H.WorkstationTarget.valid?("ubuntu-files", selection["target"]),
         {:ok, path} <- guest_path(config.dir) do
      {:ok, %{selection: selection, profile: path}}
    else
      _ -> {:error, :unavailable}
    end
  end

  def init(_, _), do: {:error, :unavailable}

  defp guest_path(path) do
    case Regex.run(~r/\A([A-Za-z]):[\\\/](.+)\z/, path) do
      [_, drive, rest] -> {:ok, "/mnt/" <> String.downcase(drive) <> "/" <> String.replace(rest, "\\", "/")}
      _ -> {:error, :unavailable}
    end
  end

  def next(s) do
    case request(s, "read") do
      {:ok, %{"state" => "idle", "health" => health}} ->
        report(s, health)
        {:idle, s}

      {:ok, %{"state" => "page", "generation" => generation, "through" => through,
              "events" => rows, "health" => health}}
      when is_list(rows) and length(rows) in 1..32 ->
        report(s, health)

        with true <- token?(%{"generation" => generation, "through" => through}),
             {:ok, events} <- normalize(rows, s, generation) do
          {:batch, events, %{"generation" => generation, "through" => through}, s}
        else
          _ -> {:error, :invalid_page}
        end

      _ ->
        report(s, nil)
        {:error, :unavailable}
    end
  end

  def ack(s, token) do
    with true <- token?(token),
         {:ok, %{"state" => "committed"}} <-
           request(s, "ack", [token["generation"], Integer.to_string(token["through"])]) do
      :ok
    else
      _ -> {:error, :ack_pending}
    end
  end

  def token?(%{"generation" => generation, "through" => through} = token),
    do: map_size(token) == 2 and hex?(generation) and is_integer(through) and through in 1..9_223_372_036_854_775_807

  def token?(_), do: false

  def normalize(rows, s, generation) do
    if hex?(generation) do
      Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
        case normalize_row(row, s, generation) do
          {:ok, event} -> {:cont, {:ok, [event | acc]}}
          _ -> {:halt, {:error, :invalid_page}}
        end
      end)
      |> case do
        {:ok, events} -> {:ok, Enum.reverse(events)}
        error -> error
      end
    else
      {:error, :invalid_page}
    end
  end

  defp normalize_row(%{"gap" => reason} = row, _, _)
       when map_size(row) == 1 and reason in ~w(source_restart checkpoint overflow incomplete paused),
       do: {:ok, row}

  defp normalize_row(%{"id" => id, "file_id" => file, "path" => path, "operation" => op,
                       "size" => size, "occurred_us" => time} = row, s, generation)
       when is_binary(file) and byte_size(file) <= 64 and is_integer(size) and size in 0..9_223_372_036_854_775_807 and
              is_integer(time) and time in 0..9_223_372_036_854_775_806 and
              op in ~w(create modify remove rename reconcile) do
    previous = row["previous_path"]

    if hex?(id) and Regex.match?(~r/\A[0-9]+-[0-9]+\z/, file) and path?(path) and
         ((op == "rename" and map_size(row) == 7 and path?(previous) and previous != path) or
            (op != "rename" and map_size(row) == 6)) do
      target = s.selection["target"]
      resource = Workstation.digest(JSON.encode!(["wsl", target["distribution"], target["root"], file]))
      {:ok, ctx} = H.WorkstationProbe.context(s.selection, generation, resource, "guest-inventory")
      fields = Map.take(row, ~w(path operation size previous_path))
      event = H.WorkstationProbe.event(ctx, fields)
      {:ok, %{event | "id" => id, "occurred_us" => time}}
    else
      {:error, :invalid_page}
    end
  end

  defp normalize_row(_, _, _), do: {:error, :invalid_page}

  defp path?(path) when is_binary(path) and byte_size(path) in 1..2048 do
    String.valid?(path) and not String.contains?(path, ["\\", ":", <<0>>]) and
      not Regex.match?(~r/[\x00-\x1f\x7f]/, path) and
      Enum.all?(String.split(path, "/"), &safe_segment?/1)
  end

  defp path?(_), do: false

  defp safe_segment?(segment) do
    lower = String.downcase(segment)
    lower not in ["", ".", ".." | ~w(node_modules target _build deps appdata private build dist venv __pycache__ htmlcov)] and
      not String.starts_with?(lower, ".") and
      not String.contains?(lower, ~w(credential secret token password id_rsa id_ed25519)) and
      not String.ends_with?(lower, ~w(.pem .key .pfx .p12 .env))
  end
  defp hex?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{32}\z/, value)

  defp request(s, verb, args \\ []) do
    distro = s.selection["target"]["distribution"]
    exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe")

    command = ["--distribution", distro, "--exec", "/usr/bin/python3",
               "/usr/local/lib/jarvis/guest_collector.py", "--profile", s.profile, "--distro", distro, verb, s.selection["id"],
               s.selection["binding"], s.selection["target"]["root"]] ++ args

    with {:ok, bytes} <- H.Process.run(exe, command, timeout: 4_000),
         {:ok, value} <- JSON.decode(bytes),
         do: {:ok, value}
  rescue
    _ -> {:error, :unavailable}
  end

  defp report(s, health) do
    key = {"desktop", s.selection["id"], "ubuntu-files"}
    if pid = Process.whereis(H.SourceManager), do: send(pid, {:guest_status, self(), key, health})
    :ok
  end
end
