defmodule NookDesktop.JarvisHost.NativeProcessIngress do
  @moduledoc "Authenticated, bounded OTLP/HTTP JSON input. Upstream OTel owns durable retry."
  import Plug.Conn
  alias NookDesktop.JarvisHost, as: H

  def init(opts), do: opts

  # Only source-specific credentials provisioned in the owner-only profile.
  # Keep the key stable across provider restarts so OTel queues can replay.
  def open(%{"id" => id, "kind" => kind}, %{dir: dir} = config)
      when kind in ~w(windows-processes ubuntu-processes) do
    selector = "publication-" <> id
    with {:ok, bytes} <- H.PrivateFiles.read(config, dir, selector),
         {:ok, %{"id" => ^id, "kind" => ^kind, "key" => key} = doc} <- JSON.decode(bytes),
         true <- map_size(doc) == 3 and is_binary(key) and Regex.match?(~r/\A[0-9a-f]{64}\z/, key) do
      {:ok, key}
    else
      _ -> {:error, :unavailable}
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
      receive_claim(conn, pid, key)
    else
      {:error, :unavailable} -> respond(conn, 503)
      _ -> respond(conn, 403)
    end
  end

  defp receive_claim(conn, pid, key) do
    ref = make_ref()
    try do
      case GenServer.call(pid, {:process_claim, ref, key}, 3_000) do
        {:ok, gate, ticket, max} ->
          try do
            case Jarvis.begin_read(gate, ticket) do
              :ok -> receive_body(conn, pid, ref, max)
              _ -> respond(conn, 503)
            end
          after
            release_input(gate, ticket)
          end
        {:error, :denied} -> respond(conn, 403)
        _ -> respond(conn, 503)
      end
    after
      # The caller generates the ref, so even a lost claim response is released.
      GenServer.cast(pid, {:process_release, ref, self()})
    end
  end

  defp receive_body(conn, pid, ref, max) do
    case body_length(conn, max) do
      {:ok, length} ->
        case read_body(conn, length: max, read_length: min(max, 16_384), read_timeout: 1_000) do
          {:ok, body, conn} when byte_size(body) == length ->
            case GenServer.call(pid, {:process_deliver, ref, body}, 6_000) do
              :committed -> respond(conn, 200)
              {:error, reason} when reason in [:invalid_process_payload, :invalid_page, :invalid_event, :invalid_item, :invalid_gap, :identity_conflict] ->
                respond(conn, 400)
              _ -> respond(conn, 503)
            end
          {:ok, body, conn} when byte_size(body) > max -> reject_body(conn, pid, ref, 413)
          {:ok, _, conn} -> reject_body(conn, pid, ref, 400)
          {:more, _, conn} -> reject_body(conn, pid, ref, 413)
          _ -> respond(conn, 503)
        end
      {:error, code} -> reject_body(conn, pid, ref, code)
    end
  end

  # The pinned OTLP exporter uses an uncompressed bytes.Reader and supplies
  # Content-Length. Reject unknown-length or conflicting framing before I/O.
  defp body_length(conn, max) do
    with [] <- get_req_header(conn, "transfer-encoding"),
         [length] <- get_req_header(conn, "content-length"),
         {n, ""} <- Integer.parse(length),
         true <- n > 0 do
      if n <= max, do: {:ok, n}, else: {:error, 413}
    else
      _ -> {:error, 400}
    end
  end

  defp reject_body(conn, pid, ref, status) do
    GenServer.cast(pid, {:process_reject, ref, self()})
    respond(conn, status)
  end

  defp release_input(gate, ticket) do
    Jarvis.release_page(gate, ticket)
  catch
    :exit, _ -> :ok
  end

  defp respond(conn, code) do
    body = case code do
      200 -> "{}"
      400 -> ~s({"message":"Invalid process input"})
      403 -> ~s({"message":"Publication denied"})
      404 -> ~s({"message":"Unknown publication endpoint"})
      413 -> ~s({"message":"Process input exceeds the admitted byte limit"})
      _ -> ~s({"message":"Admission or durable commit unavailable"})
    end
    conn = if code == 200, do: conn, else: put_resp_header(conn, "connection", "close")
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(code, body)
    |> halt()
  end
end
