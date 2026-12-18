defmodule NookDesktop.JarvisHost.ProfileLock do
  @moduledoc "Profile owner holds the native exclusive handle until shutdown."
  def open(%{dir: dir, helper: helper}) do
    port =
      Port.open({:spawn_executable, String.to_charlist(helper)}, [
        :binary,
        {:line, 64},
        :exit_status,
        :use_stdio,
        {:args, [~c"--profile-lock", String.to_charlist(dir)]}
      ])

    receive do
      {^port, {:data, {:eol, "LOCKED"}}} ->
        {:ok, {:port, port}}

      {^port, {:exit_status, _}} ->
        {:error, :locked}

      {^port, {:data, _}} ->
        Port.close(port)
        {:error, :locked}
    after
      2_000 ->
        Port.close(port)
        {:error, :locked}
    end
  rescue
    _ -> {:error, :locked}
  end

  # One outstanding request per lock. A lost reply must invalidate the
  # channel so it cannot be mistaken for the next measurement.
  def available({:port, port}, _) do
    true = Port.command(port, "S")

    receive do
      {^port, {:data, {:eol, line}}} ->
        case Integer.parse(line) do
          {number, ""} when number >= 0 -> {:ok, number}
          _ -> {:error, :unavailable}
        end
    after
      500 -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  def close({:port, port}) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    _ -> :ok
  end

end
