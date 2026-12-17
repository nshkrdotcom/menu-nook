defmodule NookDesktop.JarvisHost.WorkstationFiles do
  @moduledoc "Demand-driven Windows metadata pages and bounded, explicitly enrolled text revisions."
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
         seen: MapSet.new(),
         scan_done: false,
         removals: [],
         pending: [%{"gap" => "source_restart"}],
         due: nil,
         port: nil,
         failed: false
       }}
    else
      {:error, :unavailable}
    end
  end

  def next(%{pending: [event | rest]} = s), do: {:ok, event, %{s | pending: rest}}

  def next(%{selection: %{"kind" => "windows-files"}} = s) do
    now = System.monotonic_time(:millisecond)

    cond do
      s.removals != [] -> removal_page(s)
      s.scan_done -> finish_scan(s, now)
      is_port(s.port) -> metadata_page(s)
      s.due && s.due > now -> {:idle, s}
      true -> start_scan(s)
    end
  end

  def next(s) do
    now = System.monotonic_time(:millisecond)

    if s.due && s.due > now do
      {:idle, s}
    else
      scan(%{s | due: now + 5000})
    end
  end

  # A local page is retained in the adapter until the protected host spool
  # has sealed it. Native reads never return an unbounded whole-tree snapshot.
  def next_batch(%{pending: [_ | _]} = s) do
    {events, rest} = take_events(s.pending, [], 0)
    {:local_batch, events, %{s | pending: rest}}
  end

  def next_batch(s), do: next(s)

  defp take_events([event | rest] = all, acc, size) do
    bytes = byte_size(JSON.encode!(event))

    if length(acc) < 32 and (acc == [] or size + bytes <= 12_288) do
      take_events(rest, [event | acc], size + bytes)
    else
      {Enum.reverse(acc), all}
    end
  end

  defp take_events([], acc, _), do: {Enum.reverse(acc), []}

  defp start_scan(s) do
    port = Port.open({:spawn_executable, probe(s.helper)}, [
      :binary, :exit_status, :hide, :use_stdio, {:line, 16_384},
      args: [s.target["root"], "metadata"]
    ])

    # Keep the port in adapter state before a read; a page read is independent
    # of sealing observations and its state can survive a later admission retry.
    {:idle, %{s | port: port, seen: MapSet.new()}}
  rescue
    _ -> scan_failed(s, "incomplete")
  end

  defp metadata_page(%{port: port} = s) do
    true = Port.command(port, "next\n")

    receive do
      {^port, {:data, {:eol, bytes}}} ->
        case JSON.decode(bytes) do
          {:ok, %{"rows" => rows, "done" => done}} when is_list(rows) and length(rows) <= 32 and is_boolean(done) ->
            accept_metadata(s, rows, done)

          {:ok, %{"gap" => reason}} when reason in ~w(overflow incomplete) -> scan_failed(s, reason)
          _ -> scan_failed(s, "incomplete")
        end

      {^port, _} -> scan_failed(s, "incomplete")
    after
      1_500 -> scan_failed(s, "incomplete")
    end
  rescue
    _ -> scan_failed(s, "incomplete")
  end

  @doc false
  def accept_metadata(s, rows, done) do
    valid = Enum.all?(rows, &valid?(&1, false))
    ids = if valid, do: Enum.map(rows, &Enum.at(&1, 1)), else: []
    unique = MapSet.new(ids)

    additional = Enum.count(ids, &(not Map.has_key?(s.previous, &1)))

    if valid and map_size(s.previous) + additional <= 400_000 and MapSet.size(unique) == length(rows) and MapSet.disjoint?(s.seen, unique) and
         MapSet.size(s.seen) + length(rows) <= 200_000 do
      {known, events} =
        Enum.reduce(rows, {s.previous, []}, fn [path, id, stamp, nil], {known, events} ->
          value = {path, stamp}
          next = if known[id] == value, do: events, else: [observation(s, id, path, nil) | events]
          {Map.put(known, id, value), next}
        end)

      if done, do: close_port(s.port)
      {:idle, %{s | previous: known, seen: MapSet.union(s.seen, unique),
        pending: Enum.reverse(events), scan_done: done, port: if(done, do: nil, else: s.port)}}
    else
      scan_failed(s, "incomplete")
    end
  end

  # Only a completed traversal can establish that a previously seen file is
  # absent. Interrupted scans never issue deletions. Partial progress remains
  # a usable baseline for retry; no second full-tree array from the helper.
  defp finish_scan(s, now) do
    {present, removed} = Map.split(s.previous, MapSet.to_list(s.seen))
    removal_page(%{s | previous: present, removals: Map.to_list(removed), seen: MapSet.new(),
      scan_done: false, due: now + 5_000, failed: false})
  end

  defp removal_page(s) do
    {page, rest} = Enum.split(s.removals, 32)
    pending = for {id, {path, _}} <- page, do: metadata(s, id, %{"path" => path, "operation" => "remove"})
    {:idle, %{s | pending: pending, removals: rest}}
  end

  defp scan_failed(s, reason) do
    close_port(s.port)
    # Keep the updated state even when a gap cannot yet be sealed.
    pending = if s.failed, do: [], else: [%{"gap" => reason}]
    {:idle, %{s | port: nil, seen: MapSet.new(), scan_done: false,
      due: System.monotonic_time(:millisecond) + 5_000, failed: true, pending: pending}}
  end

  defp close_port(nil), do: :ok
  defp close_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp scan(s) do
    with {:ok, bytes} <- inventory(s, "revisions"),
         {:ok, rows} when is_list(rows) and length(rows) <= 512 <- JSON.decode(bytes),
         true <- Enum.all?(rows, &valid?(&1, true)) do
      files =
        Map.new(rows, fn [path, id, _stamp, text] ->
          {id, {path, Workstation.digest(text)}}
        end)

      if map_size(files) == length(rows),
        do: reconcile(s, files, rows),
        else: gap(s, "incomplete")
    else
      {:ok, %{"gap" => "overflow"}} -> gap(s, "overflow")
      {:error, :output_limit} -> gap(s, "overflow")
      _ -> gap(s, "incomplete")
    end
  end

  defp reconcile(s, files, rows) do
    changes =
      for [path, id, _, body] <- rows,
          s.previous[id] != files[id],
          do: observation(s, id, path, body)

    next(%{s | previous: files, pending: changes, failed: false})
  end

  defp gap(%{failed: true} = s, _), do: {:idle, s}
  defp gap(s, reason), do: {:ok, %{"gap" => reason}, %{s | failed: true}}

  defp valid?([path, id, stamp, data], content)
       when is_binary(path) and is_binary(id) and is_binary(stamp) do
    byte_size(path) in 1..2048 and byte_size(id) in 1..128 and byte_size(stamp) <= 128 and
      String.valid?(path) and not Regex.match?(~r/[\x00-\x1f\x7f]/, path) and
      not String.contains?(path, ["\\", ":", <<0>>]) and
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

    {:ok, ctx} =
      H.WorkstationProbe.context(
        s.selection,
        s.session,
        resource,
        "inventory"
      )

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

  defp probe(helper) do
    directory = case System.get_env("RELEASE_ROOT") do
      nil -> Path.dirname(helper)
      root -> Path.join(root, "bin")
    end
    Path.join(directory, "jarvis-source-probe.exe")
  end

  defp inventory(%{target: %{"environment" => "windows", "root" => root}, helper: helper}, mode) do
    H.Process.run(probe(helper), [root, mode], timeout: 2000)
  end

  defp inventory(%{target: target}, mode) do
    {exe, args} = wsl_probe(target, mode)
    H.Process.run(exe, args, timeout: 4000)
  end

  def wsl_probe(%{"environment" => "wsl", "distribution" => distro, "root" => root}, mode) do
    {Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe"),
     ["--distribution", distro, "--exec", "/usr/local/bin/jarvis-source-probe", root, mode]}
  end
end
