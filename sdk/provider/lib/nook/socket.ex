defmodule Nook.Provider.Socket do
  @moduledoc false
  @behaviour WebSock

  @impl WebSock
  def init(config) do
    send(config.owner, {:socket_join, self()})
    {:ok, config}
  end

  @impl WebSock
  def handle_in({text, [opcode: :text]}, config) when byte_size(text) <= 65_536 do
    case JSON.decode(text) do
      {:ok, %{"type" => "ping"}} ->
        {:push, {:text, ~s({"type":"pong"})}, config}

      {:ok, %{"type" => "capture_batch"} = batch} ->
        if function_exported?(config.handler, :handle_capture, 1) do
          try do
            config.handler.handle_capture(batch)
          rescue
            _ -> :ok
          end
        end

        {:ok, config}

      _ ->
        {:ok, config}
    end
  end

  def handle_in(_other, config), do: {:ok, config}

  @impl WebSock
  def handle_info({:push_json, payload}, config) do
    {:push, {:text, JSON.encode!(payload)}, config}
  end

  def handle_info(_msg, config), do: {:ok, config}

  @impl WebSock
  def terminate(_reason, _config), do: :ok
end
