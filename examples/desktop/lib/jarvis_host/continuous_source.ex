defmodule NookDesktop.JarvisHost.ContinuousSource do
  @moduledoc "Bounded authenticated retained-page adapter, shared by independently enrolled lanes."
  alias NookDesktop.JarvisHost, as: H
  @max 65_536

  def init(
        %{
          selection: %{"kind" => kind, "target" => %{"occurrence" => _}} = selection,
          config: config
        } = source,
        key,
        cursor
      )
      when kind in ~w(explorer notepad) do
    with {:ok, producer} <- H.WorkstationWindow.init(selection, config) do
      init_local(Map.put(source, :producer, {H.WorkstationWindow, producer}), key, cursor)
    end
  end

  def init(
        %{selection: %{"kind" => "ubuntu-files", "target" => %{"watch" => true}} = selection,
          config: config} = source, key, cursor
      ) do
    module =
      case H.GuestFiles.mode(selection, config) do
        :independent -> H.GuestFiles
        :legacy -> H.WorkstationFiles
        :unavailable -> nil
      end

    with true <- not is_nil(module),
         {:ok, producer} <- module.init(selection, config) do
      init_local(Map.put(source, :producer, {module, producer}), key, cursor)
    else
      false -> {:error, :unavailable}
      error -> error
    end
  end

  def init(
        %{
          selection: %{"kind" => kind, "target" => %{"environment" => env}} = selection,
          config: config
        } = source,
        key,
        cursor
      )
      when (kind == "git" and env in ~w(windows wsl)) or
             kind in ~w(windows-files ubuntu-files file-revisions) do
    module = if kind == "git", do: H.WorkstationGit, else: H.WorkstationFiles

    with {:ok, producer} <- module.init(selection, config),
         {:ok, state} <-
           H.WorkstationSource.init(Map.put(source, :producer, {module, producer}), key, cursor) do
      {:ok, %{local: state}}
    end
  end

  def init(
        %{selection: %{"kind" => kind, "target" => _} = selection, config: %{dir: _} = config} =
          source,
        key,
        cursor
      )
      when kind in ~w(powershell bash runs agents gh chrome-navigation chrome-interaction chrome-document) do
    with {:ok, producer} <- H.WorkstationPublisher.init(selection, config) do
      init_local(Map.put(source, :producer, {H.WorkstationPublisher, producer}), key, cursor)
    end
  end

  def init(%{producer: {_, _}} = source, key, cursor), do: init_local(source, key, cursor)

  def init(
        %{
          selection: selection,
          boot: boot,
          epoch: epoch,
          transport: %{key: secret, session: session} = transport
        },
        key,
        _cursor
      )
      when is_map(selection) and is_binary(boot) and is_integer(epoch) and epoch > 0 and
             is_binary(secret) and byte_size(secret) == 64 and is_binary(session) do
    {:ok, %{selection: selection, boot: boot, epoch: epoch, transport: transport, key: key}}
  end

  def init(_, _, _), do: {:error, :unavailable}

  defp init_local(source, key, cursor) do
    case H.WorkstationSource.init(source, key, cursor) do
      {:ok, state} -> {:ok, %{local: state}}
      error -> error
    end
  end

  def next(%{local: state} = s, cursor, spec) do
    case H.WorkstationSource.next(state, cursor, spec) do
      {:ok, bytes, next} -> {:ok, bytes, %{s | local: next}}
      {:idle, next} -> {:idle, %{s | local: next}}
      error -> error
    end
  end

  def next(s, cursor, spec) do
    payload = %{
      "next_seq" => cursor.next_seq,
      "checkpoint" => if(cursor.checkpoint, do: Base.encode64(cursor.checkpoint)),
      "wire" => spec.wire,
      "decoded" => spec.decoded,
      "items" => spec.items
    }

    case request(s, "read", payload) do
      {:ok, "page", bytes} ->
        validate_page(s, spec, bytes)

      {:ok, "empty", ""} ->
        :empty

      {:ok, "unavailable", ""} ->
        {:error, :unavailable}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :invalid_frame}
    end
  end

  defp validate_page(s, spec, bytes) do
    case H.RetainedPage.decode(bytes, s.key, spec) do
      {:ok, %{items: items}} ->
        if Enum.all?(items, &permitted_item?(&1, s, spec)),
          do: {:ok, bytes, s},
          else: {:error, :binding_mismatch}

      _ ->
        {:error, :invalid_page}
    end
  end

  defp permitted_item?(%Jarvis.Contracts.EvidenceIdentity.Gap{}, _, _), do: true

  defp permitted_item?(item, %{selection: %{"kind" => kind, "binding" => binding}}, spec) do
    if Jarvis.Core.Workstation.representation?(spec.representation) do
      item.fields["environment"] == binding and
        (kind not in ~w(powershell bash) or item.fields["shell"] == kind) and
        Jarvis.Core.SourceItem.valid?(item, Map.put(spec, :adapter, "workstation"))
    else
      true
    end
  end

  defp permitted_item?(_, _, _), do: true

  def ack(%{local: state} = s, page) do
    case H.WorkstationSource.ack(state, page) do
      {:ok, next} -> {:ok, %{s | local: next}}
      error -> error
    end
  end

  def ack(s, page) do
    payload = %{
      "first" => page.first,
      "last" => page.last,
      "following" => Base.encode64(page.following),
      "length" => page.length,
      "checksum" => page.checksum,
      "digest" => Base.encode16(page.digest, case: :lower)
    }

    case request(s, "ack", payload) do
      {:ok, "committed", ""} -> {:ok, s}
      _ -> {:error, :ack_pending}
    end
  end

  defp request(s, verb, payload) do
    nonce = H.id()
    binding = [s.transport.session, s.boot, s.epoch, Tuple.to_list(s.key), nonce, verb]
    body = JSON.encode!(["JWS1", "H", binding, payload])
    input = body <> "\n" <> H.Wire.mac(s.transport.key, body)

    case exchange(s, input) do
      {:ok, raw} -> response(s.transport.key, binding, raw)
      {:error, reason} -> {:error, reason}
      _ -> {:error, :transport_failed}
    end
  end

  # Only the trusted host-side broker gets this capability; external publishers
  # must use individually scoped credentials, not the native control key.
  defp exchange(%{transport: %{exchange: run, key: key}}, input) when is_function(run, 2),
    do: run.(key, input)

  defp exchange(_, _), do: {:error, :unavailable}

  @doc "Validate an exact signed response, bound to the outstanding read or ACK."
  def response(key, binding, raw) when is_binary(raw) and byte_size(raw) in 66..90_112 do
    n = byte_size(raw) - 65

    with <<body::binary-size(^n), "\n", proof::binary-size(64)>> <- raw,
         true <- Plug.Crypto.secure_compare(H.Wire.mac(key, body), proof),
         {:ok, ["JWS1", "N", ^binding, status, encoded]} <- JSON.decode(body),
         true <- status in ~w(page empty unavailable committed),
         {:ok, bytes} <- Base.decode64(encoded),
         true <- byte_size(bytes) <= @max,
         true <- (status == "page" and bytes != "") or (status != "page" and bytes == "") do
      {:ok, status, bytes}
    else
      false -> {:error, :invalid_mac}
      _ -> {:error, :invalid_frame}
    end
  end

  def response(_, _, _), do: {:error, :invalid_frame}

  @doc "Broker response encoding; never accept an unsigned publisher payload as a page."
  def signed_response(key, binding, status, bytes \\ "") do
    body = JSON.encode!(["JWS1", "N", binding, status, Base.encode64(bytes)])
    body <> "\n" <> H.Wire.mac(key, body)
  end
end
