defmodule NookDesktop.JarvisHost.CollectionControl do
  @moduledoc "Durable owner intent and observed systemd transitions; no continuous polling."
  alias NookDesktop.JarvisHost, as: H
  require Logger
  @pause "guest-collection.paused"
  @native "native-collection.json"
  @target "jarvis-collection.target"

  def configured?(%{dir: dir} = config) do
    not H.PrivateFiles.absent?(Path.join(dir, @native)) or
      Enum.any?(Map.keys(Map.get(config, :sources, %{})), fn {_, _, kind} -> kind in ~w(ubuntu-files ubuntu-processes) end)
  end
  def configured?(_), do: false

  # A partial/invalid marker still inhibits collection on startup. It is not
  # proof of a successfully persisted intent or of producer termination.
  def intent(%{dir: dir} = config) do
    path = Path.join(dir, @pause)

    with :ok <- protected_profile(config) do
      case File.lstat(path) do
        {:error, :enoent} -> :running
        {:ok, %{type: :regular, links: 1, size: size}} when size == 6 ->
          if File.read(path) == {:ok, "paused"}, do: :paused, else: :invalid
        _ -> :invalid
      end
    else
      _ -> :invalid
    end
  end

  # Only the locked profile owner/controller calls this. Exclusive creation,
  # sync, native ACL/path validation and read-back make success explicit.
  def persist_pause(%{dir: dir} = config) do
    with :ok <- protected_profile(config),
         :ok <- create_marker(Path.join(dir, @pause)),
         :paused <- intent(config) do
      :ok
    else
      _ -> {:error, :pause_intent_failed}
    end
  end

  def stop_producers(config) do
    # A stop request can fail even though every named unit has stopped. In
    # either case confirm actual state, never just the request's exit status.
    # The persisted marker prevents authorized producers from restarting.
    request = command(config, "stop")
    observed = verify(config, :stopped)

    if request != :ok or observed != :ok do
      Logger.warning("Guest stop: request=#{inspect(request)} observed=#{inspect(observed)}")
    end

    if request == :ok or intent(config) == :paused, do: observed, else: request
  end

  def stopped?(config), do: intent(config) == :paused and verify(config, :stopped) == :ok

  def resume(%{dir: dir} = config) do
    # The durable intent changes before starting units because their existing
    # ExecCondition checks this marker. A failed start reasserts pause and stops
    # any partially started units. A crash after removal means resume requested,
    # not proof that coverage has started.
    with :paused <- intent(config),
         :ok <- File.rm(Path.join(dir, @pause)),
         :running <- intent(config),
         :ok <- command(config, "start"),
         :ok <- verify(config, :active) do
      :ok
    else
      _ ->
        saved = persist_pause(config)
        stopped = stop_producers(config)
        if saved == :ok and stopped == :ok,
          do: {:error, :guest_resume_failed},
          else: {:error, :pause_intent_failed}
    end
  end

  def observed(config), do: if(configured?(config), do: verify(config, :active), else: :not_configured)

  defp create_marker(path) do
    case File.lstat(path) do
      {:error, :enoent} -> File.write(path, "paused", [:exclusive, :sync])
      {:ok, %{type: :regular, links: 1}} -> :ok
      _ -> {:error, :unsafe_file}
    end
  end

  defp protected_profile(%{helper: helper, dir: dir}) when is_binary(helper) do
    if H.Process.run(helper, ["--profile-check", dir], timeout: 2_000) == {:ok, "OK"},
      do: :ok,
      else: {:error, :unsafe_file}
  end

  defp protected_profile(_), do: {:error, :unsafe_file}

  defp command(config, verb) do
    if configured?(config) do
      # A target stop may enqueue PartOf jobs without waiting for each of them.
      # Name every enrolled unit so systemctl waits for the actual producer jobs.
      # No detached jobs, extra controller or polling loop.
      case systemctl(config, ["--no-ask-password", verb | units(config)], 35_000) do
        {:ok, _} -> :ok
        {:error, reason} ->
          Logger.warning("Guest #{verb} command failed: #{inspect(reason)}")
          {:error, :guest_transition_failed}
      end
    else
      :ok
    end
  end

  defp verify(config, expected) do
    if configured?(config) do
      units = units(config)
      args = ["show", "--all", "--no-pager", "--property=Id,LoadState,ActiveState,SubState,MainPID,ControlPID" | units]

      case systemctl(config, args, 5_000) do
        {:ok, output} ->
          case mismatches(output, units, expected) do
            [] -> :ok
            failures ->
              Logger.warning("Guest #{expected} verification failed: #{inspect(failures)}")
              {:error, :guest_state_unconfirmed}
          end

        {:error, reason} ->
          Logger.warning("Guest state query failed: #{inspect(reason)}")
          {:error, :guest_query_failed}
      end
    else
      :ok
    end
  end

  defp units(config), do: [@target, "jarvis-native-process.service" | file_units(config)]

  defp file_units(config) do
    for {{_, id, "ubuntu-files"}, _} <- Map.get(config, :sources, %{}),
        do: "jarvis-files-#{id}.service"
  end

  @doc false
  def units_match?(output, units, expected) when expected in [:active, :stopped],
    do: mismatches(output, units, expected) == []

  defp mismatches(output, units, expected) do
    # systemctl show returns one property block per explicitly named unit.
    # Missing or duplicate units cannot establish actual producer state.
    if String.valid?(output) and not String.contains?(output, <<0>>) do
      states =
        output
        |> String.replace(~r/\r+\n/, "\n")
        |> String.split(~r/\n[ \t]*\n/, trim: true)
        |> Enum.map(fn block ->
          block
          |> String.split("\n", trim: true)
          |> Enum.reduce(%{}, fn line, acc ->
            case String.split(String.trim(line), "=", parts: 2) do
              [key, value] -> Map.put(acc, key, value)
              _ -> acc
            end
          end)
        end)
        |> Enum.group_by(& &1["Id"])

      for unit <- units,
          not unit_matches?(states[unit], unit, expected),
          do: {unit, describe_state(states[unit])}
    else
      [:invalid_output_encoding]
    end
  end

  defp unit_matches?([%{"LoadState" => "loaded", "ActiveState" => "active", "SubState" => sub} = state], unit, :active) do
    if unit == @target, do: sub == "active", else: sub == "running" and positive_pid?(state["MainPID"])
  end

  defp unit_matches?([%{"LoadState" => "loaded", "ActiveState" => "inactive", "SubState" => "dead"} = state], unit, :stopped),
    do: unit == @target or (state["MainPID"] == "0" and state["ControlPID"] == "0")

  defp unit_matches?(_, _, _), do: false

  # Log only bounded state tokens, never raw WSL output or profile contents.
  defp describe_state([state]) do
    Map.new(~w(LoadState ActiveState SubState MainPID ControlPID), fn key ->
      value = state[key]
      {key, if(is_binary(value) and Regex.match?(~r/\A[a-z0-9-]{1,32}\z/, value), do: value, else: :unavailable)}
    end)
  end

  defp describe_state(nil), do: :missing
  defp describe_state(_), do: :duplicate

  defp positive_pid?(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> true
      _ -> false
    end
  end
  defp positive_pid?(_), do: false

  defp systemctl(%{dir: dir} = config, args, timeout) do
    path = Path.join(dir, @native)
    with :ok <- protected_profile(config),
         {:ok, %{type: :regular, size: n, links: 1}} when n in 1..1024 <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, %{"distribution" => distro} = doc} <- JSON.decode(bytes),
         true <- map_size(doc) == 1 and is_binary(distro) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/, distro),
         exe = Path.join(System.fetch_env!("SystemRoot"), "System32/wsl.exe") do
      H.Process.run(exe, ["--distribution", distro, "--user", "root", "--exec", "/usr/bin/systemctl" | args], timeout: timeout, report_exit: true)
    else
      {:error, :unsafe_file} -> {:error, :unsafe_file}
      _ -> {:error, :invalid_native_selection}
    end
  rescue
    _ -> {:error, :process_failed}
  end
end
