defmodule NookDesktop.JarvisHost.Watchexec do
  @moduledoc "Scoped Watchexec JSON adapter. No inventory, file reads, or independent watcher implementation."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation

  @max_pending 256
  @gap %{"gap" => "overflow"}
  @ignored ~w(.git .env .ssh .aws .gnupg node_modules target _build deps appdata private build dist venv __pycache__ htmlcov)

  def open(%{"kind" => kind, "target" => target} = selection, config)
      when kind in ~w(windows-files ubuntu-files) do
    with true <- H.WorkstationTarget.valid?(kind, target),
         {:ok, exe, prefix} <- executable(target, config) do
      # Let Watchexec apply project/VCS ignores and terminate when its
      # owning port closes stdin. Keep the admission-side scope check below.
      ignores = Enum.flat_map(@ignored, &["--ignore", "**/" <> &1])
      args = prefix ++ ["--watch", target["root"], "--workdir", target["root"], "--no-meta",
                        "--only-emit-events", "--emit-events-to=json-stdio",
                        "--no-global-ignore", "--no-follow-symlinks", "--postpone", "--stdin-quit"] ++ ignores
      port = Port.open({:spawn_executable, String.to_charlist(exe)},
        [:binary, :exit_status, :hide, :use_stdio, {:line, 16_384},
         args: Enum.map(args, &String.to_charlist/1)])
      {:ok, %{port: port, selection: selection, session: H.id(), fragment: false,
              scheduled: true, pending: [%{"gap" => "source_restart"}]}}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp executable(%{"environment" => "windows"}, %{helper: helper}) when is_binary(helper) do
    directory = case System.get_env("RELEASE_ROOT") do
      nil -> Path.dirname(helper)
      root -> Path.join(root, "bin")
    end
    path = Path.join(directory, "watchexec.exe")
    if File.regular?(path), do: {:ok, path, []}, else: {:error, :unavailable}
  end

  defp executable(%{"environment" => "wsl", "distribution" => distro}, _) do
    exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe")
    if File.regular?(exe), do: {:ok, exe, ["--distribution", distro, "--exec", "/usr/local/lib/jarvis-native-process/watchexec"]}, else: {:error, :unavailable}
  end

  defp executable(_, _), do: {:error, :unavailable}

  def accept(s, {:noeol, _}), do: enqueue(%{s | fragment: true}, [@gap])
  def accept(%{fragment: true} = s, {:eol, _}), do: %{s | fragment: false}
  def accept(s, {:eol, bytes}) do
    events =
      case JSON.decode(bytes) do
        {:ok, value} -> normalize(value, s.selection, s.session)
        _ -> [%{"gap" => "incomplete"}]
      end
    enqueue(s, events)
  end
  def accept(s, _), do: s

  defp enqueue(s, []), do: s
  defp enqueue(s, events) do
    pending = s.pending ++ events
    if length(pending) > @max_pending do
      %{s | pending: Enum.take(pending, @max_pending - 1) ++ [@gap]}
    else
      %{s | pending: pending}
    end
  end

  # Watchexec provides kind and path tags. Never infer a rename pair from an
  # ambiguous notification. Paths are relative to the explicitly enrolled root.
  def normalize(%{"tags" => tags}, selection, session) when is_list(tags) do
    fs = Enum.find(tags, &match?(%{"kind" => "fs"}, &1))
    if fs && fs["simple"] in ~w(create modify remove) do
      op = operation(fs)
      tags
      |> Enum.flat_map(fn
        %{"kind" => "path", "absolute" => path} ->
          case relative(path, selection["target"]) do
            {:ok, rel} ->
              resource = Workstation.digest(rel)
              {:ok, ctx} = H.WorkstationProbe.context(selection, session, resource, "watchexec")
              [H.WorkstationProbe.event(ctx, %{"operation" => op, "path" => rel})]
            _ -> []
          end
        _ -> []
      end)
      |> Enum.uniq_by(& &1["fields"]["path"])
    else
      []
    end
  end
  def normalize(_, _, _), do: []

  defp operation(%{"simple" => "modify", "full" => "Modify(Name(From))"}), do: "remove"
  defp operation(%{"simple" => "modify", "full" => "Modify(Name(To))"}), do: "create"
  defp operation(%{"simple" => "modify", "full" => "Modify(Name(" <> _}), do: "observed"
  defp operation(fs), do: fs["simple"]

  defp relative(path, %{"root" => root, "environment" => env}) when is_binary(path) do
    path = String.replace(path, "\\", "/")
    root = String.trim_trailing(String.replace(root, "\\", "/"), "/") <> "/"
    # Compare path components instead of slicing case-folded Unicode bytes.
    parts = String.split(path, "/")
    roots = String.split(String.trim_trailing(root, "/"), "/")
    {prefix, tail} = Enum.split(parts, length(roots))
    equal = if env == "windows", do: Enum.map(prefix, &String.downcase/1) == Enum.map(roots, &String.downcase/1), else: prefix == roots
    if equal and tail != [] do
      rel = Enum.join(tail, "/")
      if byte_size(rel) <= 512 and String.valid?(rel) and not Regex.match?(~r/[\x00-\x1f\x7f:]/, rel) and
           Enum.all?(String.split(rel, "/"), &allowed_segment?/1), do: {:ok, rel}, else: :excluded
    else
      :excluded
    end
  end
  defp relative(_, _), do: :excluded

  defp allowed_segment?(name) do
    lower = String.downcase(name)
    lower not in ["", ".", ".." | @ignored] and not String.starts_with?(lower, ".") and
      not String.contains?(lower, ~w(credential secret token password id_rsa id_ed25519)) and
      not String.ends_with?(lower, ~w(.pem .key .pfx .p12))
  end
end
