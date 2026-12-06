defmodule Nook.Provider.Router do
  @moduledoc false
  import Plug.Conn

  def init(config), do: config

  def call(conn, config) do
    if authorized?(conn, config.token) do
      dispatch(conn, config)
    else
      reply(conn, 401, %{error: "unauthorized"})
    end
  end

  defp authorized?(conn, token) do
    expected = "Bearer " <> token

    case get_req_header(conn, "authorization") do
      [value] when byte_size(value) == byte_size(expected) ->
        Plug.Crypto.secure_compare(value, expected)

      _ ->
        false
    end
  end

  defp dispatch(%{method: "GET", path_info: ["nook", "v1", "views"]} = conn, config) do
    %{status: status, actions: actions} = snapshot = config.handler.snapshot()

    capabilities =
      if function_exported?(config.handler, :handle_capture, 1),
        do: ["stream", "capture_sink"],
        else: ["stream"]

    view = %{
      version: 1,
      instance: config.instance,
      boot: config.boot,
      status: status,
      runtime: runtime_summary(config.handler),
      capabilities: capabilities,
      actions: actions
    }

    view =
      case snapshot do
        %{dashboard_port: port} when port in 1..65_535 -> Map.put(view, :dashboard_port, port)
        _ -> view
      end

    reply(conn, 200, view)
  end

  defp dispatch(%{method: "GET", path_info: ["nook", "v1", "jarvis", "stream"]} = conn, config) do
    if jarvis_allowed?(conn, config) do
      Plug.Conn.upgrade_adapter(conn, :websocket, {Nook.Provider.JarvisSocket, config, [timeout: 15_000]})
    else
      reply(conn, 404, %{error: "not available"})
    end
  end

  defp dispatch(%{method: "GET", path_info: ["nook", "v1", "jarvis", "status"]} = conn, config) do
    if jarvis_allowed?(conn, config) do
      case config.handler.jarvis_status() do
        {:ok, status} -> reply(put_resp_header(conn, "cache-control", "no-store"), 200, status)
        _ -> reply(conn, 503, %{error: "unavailable"})
      end
    else
      reply(conn, 404, %{error: "not available"})
    end
  end

  defp dispatch(%{method: "GET", path_info: ["nook", "v1", "stream"]} = conn, config) do
    Plug.Conn.upgrade_adapter(conn, :websocket, {Nook.Provider.Socket, config, [timeout: 60_000]})
  end

  defp dispatch(%{method: "POST", path_info: ["nook", "v1", "actions"]} = conn, config) do
    case read_body(conn, length: 2_048, read_length: 2_048, read_timeout: 1_000) do
      {:ok, body, conn} when byte_size(body) <= 2_048 ->
        case JSON.decode(body) do
          {:ok, %{"boot" => boot, "action" => action, "request_id" => id, "desktop" => context}}
          when is_binary(id) and byte_size(id) in 1..63 and is_binary(action) ->
            invoke(conn, config, boot, action, id, context)

          _ ->
            reply(conn, 400, %{error: "invalid action request"})
        end

      {:more, _, conn} ->
        reply(conn, 413, %{error: "request too large"})

      _ ->
        reply(conn, 400, %{error: "invalid request body"})
    end
  end

  defp dispatch(conn, _config), do: reply(conn, 404, %{error: "not found"})

  defp jarvis_allowed?(conn, config) do
    conn.host == "127.0.0.1" and get_req_header(conn, "origin") == [] and
      function_exported?(config.handler, :jarvis_enabled?, 0) and config.handler.jarvis_enabled?()
  end

  defp invoke(conn, config, boot, action, id, context) do
    %{actions: actions} = config.handler.snapshot()
    registered = Enum.find(actions, &(&1.id == action))
    allowed = registered && valid_context?(Map.get(registered, :context), context)

    cond do
      boot != config.boot ->
        reply(conn, 409, %{request_id: id, error: "provider restarted"})

      !allowed ->
        reply(conn, 400, %{request_id: id, error: "unavailable action or invalid context"})

      true ->
        case config.handler.invoke(action, context) do
          :ok -> reply(conn, 200, %{request_id: id, ok: true})
          {:error, _} -> reply(conn, 409, %{request_id: id, ok: false})
        end
    end
  end

  defp valid_context?(nil, nil), do: true

  defp valid_context?("desktop", context) when is_map(context) and map_size(context) == 6 do
    Enum.all?(
      ~w(x y window_width window_height monitor_width monitor_height),
      &is_integer(Map.get(context, &1))
    )
  end

  defp valid_context?(_, _), do: false

  defp runtime_summary(handler) do
    app = Application.get_application(handler) || inspect(handler)
    {uptime_ms, _} = :erlang.statistics(:wall_clock)
    uptime = format_uptime(div(uptime_ms, 1_000))
    procs = :erlang.system_info(:process_count)
    mem_mb = div(:erlang.memory(:total), 1_048_576)
    "#{app} | PID #{System.pid()} | Up #{uptime} | #{procs} procs | #{mem_mb} MB"
  end

  defp format_uptime(s) when s < 60, do: "#{s}s"
  defp format_uptime(s) when s < 3_600, do: "#{div(s, 60)}m #{rem(s, 60)}s"
  defp format_uptime(s), do: "#{div(s, 3_600)}h #{div(rem(s, 3_600), 60)}m"

  defp reply(conn, status, payload) do
    body = JSON.encode!(payload)

    if byte_size(body) > 16_384 do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(500, ~s({"error":"response too large"}))
    else
      conn |> put_resp_content_type("application/json") |> send_resp(status, body)
    end
  end
end
