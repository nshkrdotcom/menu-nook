defmodule NookDesktop.JarvisHost.Process do
  @moduledoc "Bounded direct process invocation; Windows helper owns child job cleanup."
  @max 262_144
  def run(exe, args, opts \\ []) do
    if is_binary(exe) and Path.type(exe) == :absolute and File.regular?(exe) do
      port = Port.open({:spawn_executable, String.to_charlist(exe)}, [
        :binary, :exit_status, :use_stdio, :stderr_to_stdout,
        {:args, Enum.map(args, &String.to_charlist/1)}, {:env, Keyword.get(opts, :env, [])}
      ])
      try do
        if input = Keyword.get(opts, :input), do: Port.command(port, input)
        collect(port, [], 0, System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 12_000))
      after
        if Port.info(port), do: Port.close(port)
      end
    else
      {:error, :unavailable}
    end
  rescue
    _ -> {:error, :process_failed}
  end

  defp collect(port, acc, size, deadline) do
    left = max(0, deadline - System.monotonic_time(:millisecond))
    receive do
      {^port, {:data, chunk}} when size + byte_size(chunk) <= @max and left > 0 ->
        collect(port, [chunk | acc], size + byte_size(chunk), deadline)
      {^port, {:data, _}} -> {:error, :output_limit}
      {^port, {:exit_status, 0}} when left > 0 -> {:ok, IO.iodata_to_binary(Enum.reverse(acc))}
      {^port, {:exit_status, _}} -> {:error, :process_failed}
    after
      left -> {:error, :timeout}
    end
  end
end
