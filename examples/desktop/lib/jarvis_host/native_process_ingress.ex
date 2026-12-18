defmodule NookDesktop.JarvisHost.NativeProcessIngress do
  @moduledoc "Authenticated, bounded OTLP/HTTP JSON input. Upstream OTel owns durable retry."
  import Plug.Conn
  alias NookDesktop.JarvisHost, as: H
  @max 524_288

  def init(opts), do: opts

  # Only source-specific credentials provisioned in the owner-only profile.
  # Keep the key stable across provider restarts so OTel queues can replay.
  def open(%{"id" => id, "kind" => kind}, %{dir: dir} = config)
      when kind in ~w(windows-processes ubuntu-processes) do
    selector = "publication-" <> id
    with {:ok, path} <- H.PrivateFiles.path(dir, selector) do
      if H.PrivateFiles.absent?(path) do
        key = H.id() <> H.id()
        bytes = JSON.encode!(%{"id" => id, "kind" => kind, "key" => key})
        with :ok <- H.PrivateFiles.write(config, dir, selector, bytes), do: {:ok, key}
      else
        with {:ok, bytes} <- H.PrivateFiles.read(config, dir, selector),
             {:ok, %{"id" => ^id, "kind" => ^kind, "key" => key} = doc} <- JSON.decode(bytes),
             true <- map_size(doc) == 3 and is_binary(key) and Regex.match?(~r/\A[0-9a-f]{64}\z/, key) do
          {:ok, key}
        else
          _ -> {:error, :unavailable}
        end
      end
    end
  end

  def call(%{request_path: "/jarvis/otlp/" <> route} = conn, _) do
    case String.split(route, "/") do
      [id, "v1", "logs"] -> receive_logs(conn, id)
      _ -> respond(conn, 404)
    end
  rescue
    _ -> respond(conn, 503)
  catch
    :exit, _ -> respond(conn, 503)
  end
  def call(conn, _), do: conn

  defp receive_logs(conn, id) do
    with true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, id) and conn.method == "POST" and
           conn.host == "127.0.0.1" and conn.remote_ip == {127, 0, 0, 1},
         [] <- get_req_header(conn, "origin"),
         [] <- get_req_header(conn, "sec-fetch-site"),
         ["application/json"] <- get_req_header(conn, "content-type"),
         encoding when encoding in [[], ["identity"]] <- get_req_header(conn, "content-encoding"),
         ["Bearer " <> key] <- get_req_header(conn, "authorization"),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, key),
         {:ok, pid} <- H.SourceManager.process_worker(id) do
      case GenServer.call(pid, {:process_claim, key}, 3_000) do
        {:ok, claim} ->
          try do
            case read_body(conn, length: @max, read_length: @max, read_timeout: 1_000) do
              {:ok, body, conn} when byte_size(body) in 1..@max ->
                case GenServer.call(pid, {:process_deliver, claim, body}, 6_000) do
                  :committed -> respond(conn, 200)
                  _ -> respond(conn, 503)
                end
              {:more, _, conn} -> respond(conn, 503)
              _ -> respond(conn, 503)
            end
          after
            GenServer.cast(pid, {:process_release, claim, self()})
          end
        {:error, :denied} -> respond(conn, 403)
        _ -> respond(conn, 503)
      end
    else
      {:error, :unavailable} -> respond(conn, 503)
      _ -> respond(conn, 403)
    end
  end

  defp respond(conn, code) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(code, "{}")
    |> halt()
  end
end
