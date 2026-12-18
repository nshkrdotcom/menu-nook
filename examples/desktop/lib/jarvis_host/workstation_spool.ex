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
         {:ok, %{"version" => 2, "scope" => scope, "page" => encoded}} <- JSON.decode(sealed),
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
         do: publish(s, bytes)
  end

  defp publish(s, bytes) do
    envelope = %{"version" => 2, "scope" => scope_digest(s), "page" => Base.encode64(bytes)}
    sealed = JSON.encode!(envelope)

    with true <- byte_size(sealed) <= @max,
         :ok <- H.PrivateFiles.write(s.config, s.config.dir, selector(s), sealed) do
      {:ok, bytes}
    else
      _ -> {:error, :unavailable}
    end
  end

  def ack(s, page) do
    with {:ok, sealed} <- H.PrivateFiles.read(s.config, s.config.dir, selector(s)),
         {:ok, %{"version" => 2, "scope" => scope, "page" => encoded}} <- JSON.decode(sealed),
         {:ok, bytes} <- Base.decode64(encoded),
         true <- scope == scope_digest(s),
         true <- :crypto.hash_equals(:crypto.hash(:sha256, bytes), page.digest),
         {:ok, path} <- H.PrivateFiles.path(s.config.dir, selector(s)),
         :ok <- File.rm(path) do
      :ok
    else
      _ -> {:error, :ack_pending}
    end
  end

  defp scope_digest(s),
    do: Jarvis.Core.Workstation.digest(:erlang.term_to_binary(s.selection, [:deterministic]))

  defp selector(%{key: {_, id, _}}), do: "workstation-" <> id
end
