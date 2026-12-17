defmodule NookDesktop.JarvisHost.WorkstationSpool do
  @moduledoc "One protected host-sealed pending page; never a publisher-accessible directory."
  alias NookDesktop.JarvisHost, as: H
  @max 65_536

  def read(s, cursor, spec) do
    with {:ok, path} <- H.PrivateFiles.path(s.config.dir, selector(s)) do
      if H.PrivateFiles.absent?(path) do
        :empty
      else
        pending(s, cursor, spec)
      end
    end
  end

  defp pending(s, cursor, spec) do
    with {:ok, sealed} <- H.PrivateFiles.read(s.config, s.config.dir, selector(s)),
         {:ok, %{"version" => 2, "scope" => scope, "page" => encoded} = envelope} <- JSON.decode(sealed),
         true <- valid_upstream?(s, envelope["upstream"]),
         {:ok, bytes} <- Base.decode64(encoded),
         {:ok, page} <- H.RetainedPage.decode(bytes, s.key, spec),
         true <-
           scope == scope_digest(s) and page.first <= cursor.next_seq and
             page.last >= cursor.next_seq - 1 do
      {:ok, bytes}
    else
      _ -> {:error, :unavailable}
    end
  end

  def seal(s, cursor, spec, event) do
    with {:ok, bytes} <- H.WorkstationPage.encode(s.key, spec, cursor, event),
         do: publish(s, bytes, nil)
  end

  def seal_local_batch(s, cursor, spec, events) do
    with {:ok, bytes} <- H.WorkstationPage.encode_many(s.key, spec, cursor, events, "observed_by_host"),
         do: publish(s, bytes, nil)
  end

  def seal_batch(s, cursor, spec, events, token) do
    with true <- H.GuestFiles.token?(token),
         {:ok, bytes} <- H.WorkstationPage.encode_many(s.key, spec, cursor, events, "source_utc") do
      publish(s, bytes, token)
    else
      _ -> {:error, :invalid_page}
    end
  end

  defp publish(s, bytes, token) do
    envelope = %{"version" => 2, "scope" => scope_digest(s), "page" => Base.encode64(bytes)}
    sealed = JSON.encode!(if(token, do: Map.put(envelope, "upstream", token), else: envelope))

    with true <- byte_size(sealed) <= @max,
         :ok <- H.PrivateFiles.write(s.config, s.config.dir, selector(s), sealed) do
      {:ok, bytes}
    else
      _ -> {:error, :unavailable}
    end
  end

  def ack(s, page) do
    with {:ok, sealed} <- H.PrivateFiles.read(s.config, s.config.dir, selector(s)),
         {:ok, %{"version" => 2, "scope" => scope, "page" => encoded} = envelope} <- JSON.decode(sealed),
         {:ok, bytes} <- Base.decode64(encoded),
         true <- scope == scope_digest(s),
         true <- :crypto.hash_equals(:crypto.hash(:sha256, bytes), page.digest),
         {:ok, path} <- H.PrivateFiles.path(s.config.dir, selector(s)),
         :ok <- upstream_ack(s, envelope["upstream"]),
         :ok <- File.rm(path) do
      :ok
    else
      _ -> {:error, :ack_pending}
    end
  end

  # The guest deletion follows canonical commit, but precedes removal of the
  # protected host page. A crash between them retries the same idempotent ACK.
  defp valid_upstream?(_, nil), do: true
  defp valid_upstream?(%{module: H.GuestFiles}, token), do: H.GuestFiles.token?(token)
  defp valid_upstream?(_, _), do: false

  defp upstream_ack(_, nil), do: :ok
  defp upstream_ack(%{module: H.GuestFiles, producer: producer}, token), do: H.GuestFiles.ack(producer, token)
  defp upstream_ack(_, _), do: {:error, :ack_pending}

  defp scope_digest(s),
    do: Jarvis.Core.Workstation.digest(:erlang.term_to_binary(s.selection, [:deterministic]))

  defp selector(%{key: {_, id, _}}), do: "workstation-" <> id
end
