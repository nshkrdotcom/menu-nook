defmodule NookDesktop.JarvisHost.WorkstationFiles do
  @moduledoc "Bounded inventory reconciliation for selected ordinary directories."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation

  def init(%{"kind" => kind, "target" => target} = selection, _) do
    if H.WorkstationTarget.valid?(kind, target) do
      {:ok,
       %{
         selection: selection,
         target: target,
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

    with {:ok, bytes} <- inventory(s.target, content),
         {:ok, rows} when is_list(rows) and length(rows) <= 512 <- JSON.decode(bytes),
         true <- Enum.all?(rows, &valid?(&1, content)) do
      files = Map.new(rows, fn [path, stamp, _] -> {path, stamp} end)

      changes =
        for [path, stamp, body] <- rows,
            s.previous[path] != stamp,
            do: observation(s, path, body, "reconcile")

      removed =
        for path <- Map.keys(s.previous),
            not content,
            not Map.has_key?(files, path),
            do: observation(s, path, nil, "remove")

      next(%{s | previous: files, pending: changes ++ removed, failed: false})
    else
      {:error, :output_limit} -> gap(s, "overflow")
      _ -> gap(s, "incomplete")
    end
  end

  defp gap(%{failed: true} = s, _), do: {:idle, s}
  defp gap(s, reason), do: {:ok, %{"gap" => reason}, %{s | failed: true}}

  defp valid?([path, stamp, data], content) when is_binary(path) and is_binary(stamp) do
    byte_size(path) in 1..2048 and not String.contains?(path, ["\\", ":", <<0>>]) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."])) and
      valid_body?(data, content)
  end

  defp valid?(_, _), do: false
  defp valid_body?(nil, false), do: true

  defp valid_body?(data, true) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, body} ->
        byte_size(body) <= 16_384 and String.valid?(body) and not String.contains?(body, <<0>>)

      _ ->
        false
    end
  end

  defp valid_body?(_, _), do: false

  defp observation(s, path, data, operation) do
    resource =
      Workstation.digest(
        JSON.encode!([s.target["environment"], s.target["distribution"], s.target["root"], path])
      )

    {:ok, ctx} = H.WorkstationProbe.context(s.selection, s.session, resource, "inventory")

    if data do
      text = Base.decode64!(data)

      fields = %{
        "operation" => "revision",
        "path" => path,
        "revision" => Workstation.digest(text)
      }

      H.WorkstationProbe.event(put_in(ctx.fields["coverage"], "complete"), fields, text)
    else
      H.WorkstationProbe.event(ctx, %{"operation" => operation, "path" => path})
    end
  end

  @windows ~S"""
  $ErrorActionPreference='Stop'
  $ProgressPreference='SilentlyContinue'
  $root=[IO.DirectoryInfo]::new($env:JARVIS_SELECTED_ROOT)
  function Check-Item($i) {
    if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'link'}
  }
  for($p=$root;$p;$p=$p.Parent){ Check-Item $p }
  if (!$root.Parent -or [IO.DriveInfo]::new($root.Root.Name).DriveType -ne 'Fixed'){throw 'root'}
  $list=[Collections.ArrayList]::new()
  function Visit-Directory($dir,$prefix) {
    foreach($i in $dir.EnumerateFileSystemInfos()) {
      if ($i.Name -match '^(\.|node_modules$|target$|_build$|deps$)|credential|secret|password|token|\.(key|pem|pfx)$' -or ($i.Attributes -band 6)) {continue}
      Check-Item $i
      $name=$prefix+$i.Name
      if($i -is [IO.DirectoryInfo]) {Visit-Directory $i ($name+'/');continue}
      $body=$null
      $stamp="$($i.LastWriteTimeUtc.Ticks)-$($i.Length)"
      if($env:JARVIS_REVISION -eq 'true'){
        if($name -notmatch '\.(md|txt|ex|exs|rs|py|js|ts|c|cpp|h)$' -or $i.Length -gt 16384){continue}
        $body=[Convert]::ToBase64String([IO.File]::ReadAllBytes($i.FullName))
        $stamp=$body
      }
      [void]$list.Add(@($name,$stamp,$body))
      if($list.Count -gt 512){throw 'overflow'}
    }
  }
  Visit-Directory $root ''
  $raw=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $list -Depth 4 -Compress));[Console]::OpenStandardOutput().Write($raw,0,$raw.Length)
  """
  @linux ~S"""
  import sys,os,base64,json,re,stat
  root,content=sys.argv[1:]
  assert root.startswith('/home/') and os.path.realpath(root)==root
  rows=[]
  def visit(fd,prefix):
      for n in os.listdir(fd):
          if re.search(r'^(\.|node_modules$|target$|_build$|deps$)|credential|secret|password|token|\.(key|pem|pfx)$',n,re.I):continue
          m=os.stat(n,dir_fd=fd,follow_symlinks=False)
          if stat.S_ISDIR(m.st_mode):
              child=os.open(n,os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=fd)
              try: visit(child,prefix+n+'/')
              finally: os.close(child)
          elif stat.S_ISREG(m.st_mode) and m.st_nlink==1:
              body=None
              stamp=str(m.st_mtime_ns)+'-'+str(m.st_size)
              if content=='true':
                  if not re.search(r'\.(md|txt|ex|exs|rs|py|js|ts|c|cpp|h)$',n,re.I) or m.st_size>16384:continue
                  with os.fdopen(os.open(n,os.O_RDONLY|os.O_NOFOLLOW,dir_fd=fd),'rb') as f:
                      body=base64.b64encode(f.read(16385)).decode()
                  stamp=body
              rows.append([prefix+n,stamp,body])
              if len(rows)>512:raise OverflowError()
  visit(os.open(root,os.O_DIRECTORY|os.O_NOFOLLOW),'')
  print(json.dumps(rows))
  """
  defp inventory(%{"environment" => "windows", "root" => root}, content) do
    exe =
      Path.join(System.fetch_env!("SystemRoot"), "System32/WindowsPowerShell/v1.0/powershell.exe")

    script = :unicode.characters_to_binary(@windows, :utf8, {:utf16, :little}) |> Base.encode64()

    H.Process.run(
      exe,
      ["-OutputFormat", "Text", "-NoProfile", "-NonInteractive", "-EncodedCommand", script],
      env: [
        {~c"JARVIS_SELECTED_ROOT", String.to_charlist(root)},
        {~c"JARVIS_REVISION", Atom.to_charlist(content)}
      ],
      timeout: 3000
    )
  end

  defp inventory(%{"environment" => "wsl", "root" => root, "distribution" => distro}, content) do
    exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe")

    H.Process.run(
      exe,
      [
        "--distribution",
        distro,
        "--exec",
        "/usr/bin/python3",
        "-I",
        "-c",
        @linux,
        root,
        to_string(content)
      ],
      timeout: 4000
    )
  end
end
