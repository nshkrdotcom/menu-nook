defmodule NookDesktop.JarvisHost.Process do
  @moduledoc "Bounded direct process invocation; Windows helper owns child job cleanup."
  @max 262_144
  def run(exe, args, opts \\ []) do
    if is_binary(exe) and Path.type(exe) == :absolute and File.regular?(exe) do
      port =
        Port.open({:spawn_executable, String.to_charlist(exe)}, [
          :binary,
          :exit_status,
          :use_stdio,
          :hide,
          :stderr_to_stdout,
          {:args, Enum.map(args, &String.to_charlist/1)},
          {:env, Keyword.get(opts, :env, [])}
        ])

      try do
        if input = Keyword.get(opts, :input), do: Port.command(port, input)

        collect(
          port,
          [],
          0,
          System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 12_000),
          Keyword.get(opts, :report_exit, false)
        )
      after
        close(port)
      end
    else
      {:error, :unavailable}
    end
  rescue
    _ -> {:error, :process_failed}
  end

  @doc "Exchange one framed request on a port owned by the calling OTP process."
  def exchange(exe, args, input, timeout)
      when is_binary(input) and byte_size(input) in 1..8192 do
    key = {__MODULE__, :exchange, exe, args}

    case exchange_port(key, exe, args) do
      {:ok, port} -> exchange_request(key, port, input, timeout)
      error -> error
    end
  end

  defp exchange_port(key, exe, args) do
    port = Process.get(key)

    if is_port(port) and Port.info(port) do
      {:ok, port}
    else
      if is_binary(exe) and Path.type(exe) == :absolute and File.regular?(exe) do
        port = Port.open({:spawn_executable, String.to_charlist(exe)}, [
          :binary, :exit_status, :use_stdio, :hide, {:packet, 4},
          {:args, Enum.map(args, &String.to_charlist/1)}
        ])
        Process.put(key, port)
        {:ok, port}
      else
        {:error, :unavailable}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp exchange_request(key, port, input, timeout) do
    true = Port.command(port, input)

    receive do
      {^port, {:data, <<>>}} -> {:error, :transport_failed}
      {^port, {:data, bytes}} when byte_size(bytes) <= @max -> {:ok, bytes}
      {^port, {:data, _}} -> drop_exchange(key, port, :output_limit)
      {^port, {:exit_status, _}} -> drop_exchange(key, port, :transport_failed)
    after
      timeout -> drop_exchange(key, port, :timeout)
    end
  rescue
    _ -> drop_exchange(key, port, :transport_failed)
  end

  defp drop_exchange(key, port, reason) do
    Process.delete(key)
    close(port)
    {:error, reason}
  end

  # A port can disappear between info/1 and close/1 after exit_status.
  # Cleanup must not turn an already collected successful result into failure.
  defp close(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp collect(port, acc, size, deadline, report_exit) do
    left = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, chunk}} when size + byte_size(chunk) <= @max and left > 0 ->
        collect(port, [chunk | acc], size + byte_size(chunk), deadline, report_exit)

      {^port, {:data, _}} when left == 0 ->
        {:error, :timeout}

      {^port, {:data, _}} ->
        {:error, :output_limit}

      {^port, {:exit_status, 0}} when left > 0 ->
        {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

      {^port, {:exit_status, _}} when left == 0 ->
        {:error, :timeout}

      {^port, {:exit_status, status}} ->
        {:error, if(report_exit, do: {:exit_status, status}, else: :process_failed)}
    after
      left -> {:error, :timeout}
    end
  end
end
