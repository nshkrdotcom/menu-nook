defmodule NookDesktop.JarvisHost.WorkstationSpool do
  @moduledoc "One protected host-sealed pending page; never a publisher-accessible directory."
  alias NookDesktop.JarvisHost, as: H
  @max 65_536

  def read(s, cursor, spec) do
    with {:ok, path} <- H.PrivateFiles.path(s.config.dir, selector(s)) do
      if H.PrivateFiles.absent?(path) do
        :empty
      else
        with {:ok, sealed} <- H.PrivateFiles.read(s.config, s.config.dir, selector(s)),
             {:ok, %{"version" => 1, "boot" => boot, "epoch" => epoch, "page" => encoded}} <- JSON.decode(sealed),
             {:ok, bytes} <- Base.decode64(encoded),
             {:ok, page} <- H.RetainedPage.decode(bytes, s.key, spec),
             true <- (boot == s.boot and epoch == s.epoch) or page.last < cursor.next_seq do
          {:ok, bytes}
        else
          _ -> {:error, :unavailable}
        end
      end
    end
  end

  def seal(s, cursor, spec, event) do
    with {:ok, bytes} <- H.WorkstationPage.encode(s.key, spec, cursor, event),
         sealed = JSON.encode!(%{"version" => 1, "boot" => s.boot, "epoch" => s.epoch,
           "page" => Base.encode64(bytes)}),
         true <- byte_size(sealed) <= @max,
         :ok <- H.PrivateFiles.write(s.config, s.config.dir, selector(s), sealed) do
      {:ok, bytes}
    else
      _ -> {:error, :unavailable}
    end
  end

  def ack(s, page) do
    with {:ok, sealed} <- H.PrivateFiles.read(s.config, s.config.dir, selector(s)),
         {:ok, %{"version" => 1, "page" => encoded}} <- JSON.decode(sealed),
         {:ok, bytes} <- Base.decode64(encoded),
         true <- :crypto.hash_equals(:crypto.hash(:sha256, bytes), page.digest),
         {:ok, path} <- H.PrivateFiles.path(s.config.dir, selector(s)),
         :ok <- File.rm(path) do
      :ok
    else
      _ -> {:error, :ack_pending}
    end
  end

  defp selector(%{key: {_, id, _}}), do: "workstation-" <> id
end
