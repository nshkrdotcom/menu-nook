defmodule NookDesktop.JarvisHost.WorkstationFiles do
  @moduledoc "Bounded inventory reconciliation for selected ordinary directories."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation

  def init(%{"kind" => kind, "target" => target} = selection, %{helper: helper}) do
    if H.WorkstationTarget.valid?(kind, target) do
      {:ok,
       %{
         selection: selection,
         target: target,
         helper: helper,
         session: H.id(),
         previous: %{},
         pending: [%{"gap" => "source_restart"}],
         due: nil,
         failed: false
       }}
    else
      {:error, :unavailable}
    end
  end

  def next(%{pending: [event | rest]} = s), do: {:ok, event, %{s | pending: rest}}

  def next(s) do
    now = System.monotonic_time(:millisecond)

    if s.due && s.due > now do
      {:idle, s}
    else
      scan(%{s | due: now + 5000})
    end
  end

  defp scan(s) do
    content = s.selection["kind"] == "file-revisions"

    mode = if content, do: "revisions", else: "metadata"

    with {:ok, bytes} <- inventory(s, mode),
         {:ok, rows} when is_list(rows) and length(rows) <= 512 <- JSON.decode(bytes),
         true <- Enum.all?(rows, &valid?(&1, content)) do
      files =
        Map.new(rows, fn [path, id, stamp, text] ->
          {id, {path, if(text, do: Workstation.digest(text), else: stamp)}}
        end)

      if map_size(files) == length(rows),
        do: reconcile(s, files, rows, content),
        else: gap(s, "incomplete")
    else
      {:ok, %{"gap" => "overflow"}} -> gap(s, "overflow")
      {:error, :output_limit} -> gap(s, "overflow")
      _ -> gap(s, "incomplete")
    end
  end

  defp reconcile(s, files, rows, content) do
    changes =
      for [path, id, _, body] <- rows,
          s.previous[id] != files[id],
          do: observation(s, id, path, body)

    removed =
      for {id, {path, _}} <- s.previous,
          not content,
          not Map.has_key?(files, id),
          do: metadata(s, id, %{"path" => path, "operation" => "remove"})

    next(%{s | previous: files, pending: changes ++ removed, failed: false})
  end

  defp gap(%{failed: true} = s, _), do: {:idle, s}
  defp gap(s, reason), do: {:ok, %{"gap" => reason}, %{s | failed: true}}

  defp valid?([path, id, stamp, data], content)
       when is_binary(path) and is_binary(id) and is_binary(stamp) do
    byte_size(path) in 1..2048 and not String.contains?(path, ["\\", ":", <<0>>]) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."])) and
      valid_body?(data, content)
  end

  defp valid?(_, _), do: false
  defp valid_body?(nil, false), do: true

  defp valid_body?(data, true) when is_binary(data),
    do: byte_size(data) <= 16_384 and not String.contains?(data, <<0>>)

  defp valid_body?(_, _), do: false

  defp context(s, id) do
    resource =
      Workstation.digest(
        JSON.encode!([s.target["environment"], s.target["distribution"], s.target["root"], id])
      )

    {:ok, ctx} = H.WorkstationProbe.context(s.selection, s.session, resource, "inventory")
    ctx
  end

  defp metadata(s, id, fields), do: H.WorkstationProbe.event(context(s, id), fields)

  defp observation(s, id, path, nil) do
    fields =
      case s.previous[id] do
        {old, _} when old != path -> %{"operation" => "rename", "previous_path" => old}
        {_, _} -> %{"operation" => "modify"}
        nil -> %{"operation" => "reconcile"}
      end

    metadata(s, id, Map.put(fields, "path", path))
  end

  defp observation(s, id, path, text) do
    ctx = context(s, id)
    fields = %{"operation" => "revision", "path" => path, "revision" => Workstation.digest(text)}
    H.WorkstationProbe.event(put_in(ctx.fields["coverage"], "complete"), fields, text)
  end

  defp inventory(%{target: %{"environment" => "windows", "root" => root}, helper: helper}, mode) do
    directory =
      case System.get_env("RELEASE_ROOT") do
        nil -> Path.dirname(helper)
        root -> Path.join(root, "bin")
      end

    probe = Path.join(directory, "jarvis-source-probe.exe")
    H.Process.run(probe, [root, mode], timeout: 2000)
  end

  defp inventory(
         %{target: %{"environment" => "wsl", "root" => root, "distribution" => distro}},
         mode
       ) do
    exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe")

    H.Process.run(
      exe,
      ["--distribution", distro, "--exec", "/usr/local/bin/jarvis-source-probe", root, mode],
      timeout: 4000
    )
  end
end
