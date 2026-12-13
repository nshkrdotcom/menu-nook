defmodule NookDesktop.JarvisHost.EditorSource do
  @moduledoc "Full-text LSP notifications, exact enrolled URI, one sealed durable pending page."
  alias NookDesktop.JarvisHost, as: H
  @max_body 32_768

  def enrollment(config, selections) when is_list(selections) and length(selections) <= 4 do
    # Give an exact URI one opaque resource within this enrollment. Binding
    # IDs still identify individual readers, receipts, grants and cursors.
    bindings = Enum.group_by(selections, & &1["uri"], & &1["id"])

    Enum.reduce(selections, {[], %{}, %{}}, fn selection, {ds, gs, ss} ->
      %{"id" => id, "uri" => uri} = selection

      true =
        map_size(selection) == 2 and is_binary(id) and Regex.match?(~r/\A[0-9a-f]{32}\z/, id) and
          is_binary(uri) and byte_size(uri) in 1..2048 and String.starts_with?(uri, "file:///")

      resource = Jarvis.Core.SourceItem.resource_id("editor", {uri, Enum.sort(bindings[uri])})
      key = {"desktop", id, "editor"}
      false = Map.has_key?(gs, key)

      d =
        H.JournalProfile.descriptor(
          key,
          "editor",
          resource,
          "editor.text",
          ~w(capture retain owner_display index extract answer)
        )

      spec = %{
        scope: "desktop",
        locator: resource,
        representation: "editor.text",
        wire: 65_536,
        decoded: 131_072,
        items: 1
      }

      source = %{
        adapter: __MODULE__,
        config: Map.take(config, [:dir, :helper]),
        id: id,
        uri: uri,
        resource: resource
      }

      {ds ++ [d],
       Map.put(gs, key, %{
         capture: spec,
         retain: true,
         owner_display: true,
         extract: true,
         answer: true
       }), Map.put(ss, key, source)}
    end)
  end

  def init(%{id: id} = source, {"desktop", id, "editor"} = key, _cursor),
    do:
      {:ok,
       Map.merge(source, %{
         key: key,
         socket: nil,
         session: H.id(),
         gap: true,
         version: nil,
         phase: :initialize
       })}

  def next(s, cursor, spec) do
    # The only private file read is the single, previously sealed pending page.
    {:ok, path} = H.PrivateFiles.path(s.config.dir, selector(s))

    if H.PrivateFiles.absent?(path) do
      acquire(s, cursor, spec)
    else
      case H.PrivateFiles.read(s.config, s.config.dir, selector(s)) do
        {:ok, bytes} -> {:ok, bytes, s}
        _ -> {:error, :unavailable}
      end
    end
  end

  defp acquire(%{socket: nil} = s, cursor, spec) do
    case H.EditorRelay.take(s.id) do
      {:ok, socket} ->
        acquire(
          %{s | socket: socket, gap: true, session: H.id(), version: nil, phase: :initialize},
          cursor,
          spec
        )

      :empty ->
        :empty

      _ ->
        {:error, :unavailable}
    end
  end

  defp acquire(%{gap: true} = s, cursor, spec) do
    seal(
      %{s | gap: false},
      cursor,
      %{"gap" => "source_restart", "count" => nil, "start_us" => nil, "end_us" => nil},
      spec
    )
  end

  defp acquire(s, cursor, spec) do
    case frame(s.socket) do
      {:ok, message} ->
        case notification(Map.put(s, :position, cursor.next_seq), message) do
          {:ok, item, next} ->
            seal(next, cursor, item, spec)

          {:reply, result, next} ->
            :ok = reply(s.socket, message["id"], result)
            {:idle, next}

          {:ignore, next} ->
            {:idle, next}

          _ ->
            {:error, :invalid_editor_message}
        end

      :idle ->
        :empty

      _ ->
        {:error, :editor_disconnected}
    end
  end

  defp seal(s, c, item, spec) do
    first = c.next_seq

    page = %{
      "version" => 1,
      "stream" => Tuple.to_list(s.key),
      "first" => first,
      "last" => first,
      "previous" => if(c.checkpoint, do: Base.encode64(c.checkpoint)),
      "following" => Base.encode64("editor:" <> Integer.to_string(first)),
      "items" => [item]
    }

    bytes = JSON.encode!(page)

    with true <- byte_size(bytes) <= spec.wire,
         {:ok, _} <- H.RetainedPage.decode(bytes, s.key, spec),
         :ok <- H.PrivateFiles.write(s.config, s.config.dir, selector(s), bytes) do
      {:ok, bytes, s}
    else
      _ -> {:error, :unavailable}
    end
  end

  def ack(s, page) do
    with {:ok, bytes} <- H.PrivateFiles.read(s.config, s.config.dir, selector(s)),
         true <- byte_size(bytes) == page.length and :erlang.crc32(bytes) == page.checksum,
         {:ok, path} <- H.PrivateFiles.path(s.config.dir, selector(s)),
         :ok <- File.rm(path) do
      {:ok, s}
    else
      _ -> {:error, :ack_pending}
    end
  end

  defp selector(s), do: "editor-" <> s.id

  defp frame(socket) do
    case :gen_tcp.recv(socket, 1, 100) do
      {:ok, byte} ->
        with {:ok, header} <- header(socket, byte, System.monotonic_time(:millisecond) + 600),
             [_, length] <-
               Regex.run(
                 ~r/\AContent-Length: ([1-9][0-9]{0,4})\r\n(?:Content-Type: application\/vscode-jsonrpc; charset=utf-8\r\n)?\r\n\z/i,
                 header
               ),
             n when n in 1..@max_body <- String.to_integer(length),
             {:ok, body} <- :gen_tcp.recv(socket, n, 600),
             {:ok, %{"jsonrpc" => "2.0"} = message} <- JSON.decode(body) do
          {:ok, message}
        else
          _ -> {:error, :invalid_frame}
        end

      {:error, :timeout} ->
        :idle

      _ ->
        {:error, :closed}
    end
  end

  defp header(socket, acc, deadline) do
    cond do
      byte_size(acc) > 256 ->
        {:error, :header_limit}

      String.ends_with?(acc, "\r\n\r\n") ->
        {:ok, acc}

      true ->
        case :gen_tcp.recv(socket, 1, max(0, deadline - System.monotonic_time(:millisecond))) do
          {:ok, byte} -> header(socket, acc <> byte, deadline)
          error -> error
        end
    end
  end

  # Use the pinned library's generated request/notification schemas without
  # its asynchronous server mailbox: one bounded frame must own a read ticket
  # until admitted. Its default error logging can include the entire payload,
  # so only controlled protocol outcomes leave this adapter.
  def notification(s, %{"jsonrpc" => "2.0", "method" => method} = message) do
    if method in ["initialize", "shutdown"] and Map.has_key?(message, "id") do
      case GenLSP.Requests.new(message) do
        {:ok, request} -> request(s, request)
        _ -> {:error, :invalid_request}
      end
    else
      decode_notification(method, message, s)
    end
  rescue
    _ -> {:error, :invalid_editor_message}
  end

  def notification(_, _), do: {:error, :invalid_editor_message}

  defp request(%{phase: :initialize} = s, %{__struct__: GenLSP.Requests.Initialize}) do
    {:reply,
     %{
       "capabilities" => %{
         "textDocumentSync" => %{
           "openClose" => true,
           "change" => 1,
           "save" => %{"includeText" => false}
         }
       }
     }, %{s | phase: :initializing}}
  end

  defp request(%{phase: :ready} = s, %{__struct__: GenLSP.Requests.Shutdown}),
    do: {:reply, nil, %{s | phase: :shutdown}}

  defp request(_, _), do: {:error, :invalid_lifecycle}

  defp notice(%{phase: :initializing} = s, %{__struct__: GenLSP.Notifications.Initialized}),
    do: {:ignore, %{s | phase: :ready}}

  defp notice(%{phase: :shutdown}, %{__struct__: GenLSP.Notifications.Exit}),
    do: {:error, :editor_disconnected}

  defp notice(%{phase: :ready, version: nil} = s, %{
         __struct__: GenLSP.Notifications.TextDocumentDidOpen,
         params: %{text_document: %{uri: uri, version: version, text: content}}
       }),
       do: text(%{s | session: H.id()}, uri, version, content)

  defp notice(%{phase: :ready, version: v} = s, %{
         __struct__: GenLSP.Notifications.TextDocumentDidChange,
         params: %{text_document: %{uri: uri, version: version}, content_changes: [change]}
       })
       when is_integer(v) do
    case change do
      %{text: content} ->
        if is_nil(Map.get(change, :range)) and is_nil(Map.get(change, :range_length)),
          do: text(s, uri, version, content),
          else: {:error, :incremental_not_negotiated}

      _ ->
        {:error, :invalid_change}
    end
  end

  defp notice(%{phase: :ready, uri: uri, version: v} = s, %{
         __struct__: GenLSP.Notifications.TextDocumentDidSave,
         params: %{text_document: %{uri: uri}}
       })
       when is_integer(v), do: lifecycle(s, "save_notified")

  defp notice(%{phase: :ready, uri: uri, version: v} = s, %{
         __struct__: GenLSP.Notifications.TextDocumentDidClose,
         params: %{text_document: %{uri: uri}}
       })
       when is_integer(v) do
    {:ok, item, next} = lifecycle(s, "closed")
    {:ok, item, %{next | version: nil}}
  end

  defp notice(_, _), do: {:error, :unauthorized_or_unsupported}

  defp lifecycle(s, operation) do
    time = System.system_time(:microsecond)
    position = s.position

    row = %{
      "kind" => "editor.lifecycle",
      "key" => s.session,
      "revision" => "#{operation}:#{position}",
      "resource" => s.resource,
      "representation" => "editor.text",
      "occurred_us" => time,
      "time_basis" => "observed_by_host",
      "uncertainty_us" => 1_000_000,
      "origins" => [[s.session <> ":lifecycle", position, position, nil, time, time + 1]],
      "fields" => %{"operation" => operation, "version" => s.version},
      "parts" => []
    }

    {:ok, row, s}
  end

  defp text(%{uri: uri} = s, uri, version, text)
       when is_integer(version) and version >= 0 and is_binary(text) and
              byte_size(text) <= @max_body do
    if String.valid?(text) and (is_nil(s.version) or version > s.version) do
      time = System.system_time(:microsecond)

      row = %{
        "kind" => "editor.change",
        "key" => s.session,
        "revision" => version,
        "resource" => s.resource,
        "representation" => "editor.text",
        "occurred_us" => time,
        "time_basis" => "observed_by_host",
        "uncertainty_us" => 1_000_000,
        "origins" => [[s.session, version, version, nil, time, time + 1]],
        "fields" => %{},
        "parts" => [
          %{
            "key" => "text",
            "media" => "text/plain",
            "fidelity" => "source_text",
            "bytes" => Base.encode64(text),
            "extent" => nil
          }
        ]
      }

      {:ok, row, %{s | version: version}}
    else
      {:error, :invalid_version}
    end
  end

  defp text(_, _, _, _), do: {:error, :unauthorized_buffer}

  defp reply(socket, id, result) do
    bytes = JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
    :gen_tcp.send(socket, "Content-Length: #{byte_size(bytes)}\r\n\r\n" <> bytes)
  end

  defp decode_notification(method, message, s) do
    if method in ~w(initialized exit textDocument/didOpen textDocument/didChange textDocument/didSave textDocument/didClose) and
         not Map.has_key?(message, "id") do
      case GenLSP.Notifications.new(message) do
        {:ok, note} -> notice(s, note)
        _ -> {:error, :invalid_notification}
      end
    else
      {:error, :unauthorized_or_unsupported}
    end
  end
end
