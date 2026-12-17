defmodule NookDesktop.JarvisHost.WorkstationPublisher do
  @moduledoc "One owner-only capability per armed stream, one outstanding local report."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation

  def init(%{"id" => id, "kind" => kind, "target" => target} = selection, config) do
    selector = "publication-" <> id
    key = H.id() <> H.id()

    with true <- H.WorkstationTarget.valid?(kind, target),
         {:ok, path} <- H.PrivateFiles.path(config.dir, selector),
         :ok <- retire(config, selector, path),
         {:ok, listener} <-
           :gen_tcp.listen(0, [
             :binary,
             ip: {127, 0, 0, 1},
             active: false,
             packet: 4,
             packet_size: 32_768,
             backlog: 4,
             send_timeout: 300
           ]),
         {:ok, port} <- :inet.port(listener),
         grant = JSON.encode!(%{port: port, key: key, kind: kind, target: target}),
         :ok <- H.PrivateFiles.write(config, config.dir, selector, grant) do
      {:ok, %{selection: selection, key: key, listener: listener, client: nil, restart: true}}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp retire(config, selector, path) do
    if H.PrivateFiles.absent?(path) do
      :ok
    else
      with {:ok, _} <- H.PrivateFiles.read(config, config.dir, selector), do: File.rm(path)
    end
  end

  def next(%{restart: true} = s), do: {:ok, %{"gap" => "source_restart"}, %{s | restart: false}}

  def next(s) do
    case :gen_tcp.accept(s.listener, 1) do
      {:ok, client} -> receive_report(client, s)
      {:error, :timeout} -> {:idle, s}
      _ -> {:error, :unavailable}
    end
  end

  defp receive_report(client, s) do
    nonce = H.id()

    with :ok <- :gen_tcp.send(client, nonce <> :crypto.mac(:hmac, :sha256, s.key, nonce)),
         {:ok, <<proof::binary-size(32), body::binary>>} <- :gen_tcp.recv(client, 0, 500),
         true <- :crypto.hash_equals(proof, :crypto.mac(:hmac, :sha256, s.key, nonce <> body)),
         {:ok, %{"session" => session, "scope" => scope, "data" => data} = report} <-
           JSON.decode(body),
         true <- map_size(report) == 3 and H.Wire.id?(session) and is_map(data),
         %{"kind" => kind, "target" => target} <- s.selection,
         true <- scoped?(kind, target, scope),
         target = event_target(kind, target, scope),
         {:ok, fields, text} <- fields(kind, data, target),
         resource =
           Workstation.digest(
             JSON.encode!([
               target["environment"],
               target["distribution"],
               target["root"] || scope,
               fields["document"]
             ])
           ),
         {:ok, ctx} <-
           H.WorkstationProbe.context(s.selection, session, resource, "owner-publisher") do
      ctx = if text, do: put_in(ctx.fields["coverage"], "complete"), else: ctx
      {:ok, H.WorkstationProbe.event(ctx, fields, text), %{s | client: client}}
    else
      _ ->
        :gen_tcp.close(client)
        {:idle, s}
    end
  end

  defp event_target(_, %{"environment" => "wsl"} = target, [_, cwd]), do: %{target | "root" => cwd}
  defp event_target("powershell", target, cwd), do: %{target | "root" => cwd}
  defp event_target(_, target, _), do: target

  defp scoped?(_, %{"environment" => "wsl", "distribution" => distro, "root" => root}, [distro, cwd])
       when is_binary(cwd) do
    (cwd == root or String.starts_with?(cwd, root <> "/")) and
      byte_size(cwd) <= 1024 and not String.contains?(cwd, [<<0>>, "//"]) and
      not Enum.any?(String.split(cwd, "/"), &(&1 in [".", ".."]))
  end

  defp scoped?(_, %{"environment" => "wsl"}, _), do: false

  defp scoped?("powershell", %{"environment" => "windows", "root" => root}, scope),
    do: powershell_scope?(root, scope)

  defp scoped?(_, %{"environment" => "windows", "root" => root}, scope) when is_binary(scope) do
    Path.type(scope) == :absolute and Path.expand(root) == Path.expand(scope)
  end

  defp scoped?(_, %{"origin" => origin}, scope), do: origin == scope
  defp scoped?(_, _, _), do: false

  # Case-insensitive Windows containment with component boundaries. Reject
  # ambiguous paths before comparison (no relative paths, dot segments,
  # alternate data streams, UNC/device paths, or trailing dots/spaces).
  @doc false
  def powershell_scope?(root, cwd) do
    with {:ok, parent} <- windows_components(root),
         {:ok, child} <- windows_components(cwd) do
      Enum.take(child, length(parent)) == parent
    else
      _ -> false
    end
  end

  defp windows_components(path) when is_binary(path) and byte_size(path) in 4..1024 do
    normalized = String.replace(path, "\\", "/")
    with true <- Regex.match?(~r/\A[A-Za-z]:\/[^:]+\z/, normalized),
         false <- Regex.match?(~r/[\x00-\x1f\x7f]/, normalized),
         [drive | parts] <- String.split(normalized, "/"),
         true <- Enum.all?(parts, &(&1 not in ["", ".", ".."] and not String.ends_with?(&1, [".", " "]))) do
      {:ok, Enum.map([drive | parts], &String.downcase/1)}
    else
      _ -> :error
    end
  end
  defp windows_components(_), do: :error

  def discard(%{client: client}) when not is_nil(client), do: :gen_tcp.close(client)
  def discard(_), do: :ok

  def commit(%{client: nil} = s), do: s

  def commit(s) do
    :gen_tcp.send(s.client, "committed")
    :gen_tcp.close(s.client)
    %{s | client: nil}
  end

  defp fields(kind, %{"tool" => tool, "run" => run} = data, target)
       when kind in ~w(powershell bash runs) and
              tool in ~w(git gh mix cargo cmake ninja msbuild dotnet npm python node wsl) do
    with true <- H.Wire.id?(run), {:ok, status} <- lifecycle(data) do
      common = Map.merge(status, %{"tool" => tool, "run" => run})
      cwd = Workstation.digest(target["root"])

      {:ok,
       if(kind == "runs", do: common, else: Map.merge(common, %{"shell" => kind, "cwd" => cwd})),
       nil}
    end
  end

  defp fields("agents", %{"type" => _, "turn" => turn} = data, _) when map_size(data) == 2 do
    with true <- H.Wire.id?(turn), {:ok, op} <- H.WorkstationProbe.codex_kind(data) do
      {:ok, %{"operation" => op, "turn" => turn, "agent" => "codex"}, nil}
    end
  end

  defp fields("gh", %{"operation" => op, "number" => _, "state" => _} = data, target)
       when map_size(data) == 3 do
    with {:ok, fields} <- H.WorkstationProbe.gh_result(data, op) do
      {:ok, Map.put(fields, "repository", Workstation.digest(target["root"])), nil}
    end
  end

  defp fields(
         "chrome-navigation",
         %{"url" => url, "document" => _, "tab" => _, "operation" => _} = data,
         target
       )
       when map_size(data) == 4 and is_binary(url) do
    if String.starts_with?(url, String.trim_trailing(target["origin"], "/") <> "/"),
      do: {:ok, data, nil}
  end

  defp fields("chrome-interaction", %{"operation" => _, "target" => _, "document" => _} = data, _)
       when map_size(data) == 3, do: {:ok, data, nil}

  defp fields("chrome-document", %{"text" => text, "document" => doc} = data, _)
       when map_size(data) == 2 and is_binary(text) and byte_size(text) <= 16_384,
       do:
         {:ok,
          %{"operation" => "revision", "document" => doc, "revision" => Workstation.digest(text)},
          text}

  defp fields(_, _, _), do: :invalid

  defp lifecycle(%{"operation" => op} = data)
       when op in ~w(start interrupt) and map_size(data) == 3, do: {:ok, %{"operation" => op}}

  defp lifecycle(%{"operation" => "result", "exit_code" => n} = data)
       when map_size(data) == 4 and is_integer(n) and n in -2_147_483_648..2_147_483_647,
       do: {:ok, H.WorkstationProbe.run_result(n)}

  defp lifecycle(_), do: :invalid
end
