defmodule NookDesktop.JarvisHost.CollectionControl do
  @moduledoc "Durable owner intent and observed systemd transitions; no continuous polling."
  alias NookDesktop.JarvisHost, as: H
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
    with :ok <- command(config, "stop"), :ok <- verify(config, :stopped), do: :ok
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
         :ok <- command(config, "restart"),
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
      case systemctl(config, [verb, @target], 35_000) do
        {:ok, _} -> :ok
        _ -> {:error, :guest_transition_failed}
      end
    else
      :ok
    end
  end

  defp verify(config, expected) do
    if configured?(config) do
      units = [@target, "jarvis-native-process.service" | file_units(config)]
      args = ["show", "--no-pager", "--property=Id,LoadState,ActiveState,SubState,MainPID,ControlPID" | units]
      with {:ok, output} <- systemctl(config, args, 5_000),
           true <- units_match?(output, units, expected) do
        :ok
      else
        _ -> {:error, :guest_state_unconfirmed}
      end
    else
      :ok
    end
  end

  defp file_units(config) do
    for {{_, id, "ubuntu-files"}, _} <- Map.get(config, :sources, %{}),
        do: "jarvis-files-#{id}.service"
  end

  @doc false
  def units_match?(output, units, expected) when expected in [:active, :stopped] do
    # systemctl show returns one property block per named unit. Do not infer
    # child state from the target's Wants= or a successful command exit.
    states =
      output
      |> String.replace("\r\n", "\n")
      |> String.split(~r/\n\s*\n/, trim: true)
      |> Enum.map(fn block ->
        block
        |> String.split("\n", trim: true)
        |> Enum.reduce(%{}, fn line, acc ->
          case String.split(line, "=", parts: 2) do
            [key, value] -> Map.put(acc, key, value)
            _ -> acc
          end
        end)
      end)
      |> Map.new(&{&1["Id"], &1})

    Enum.all?(units, fn unit ->
      case states[unit] do
        %{"LoadState" => "loaded", "ActiveState" => "active", "SubState" => sub} = state when expected == :active ->
          if unit == @target, do: sub == "active", else: sub == "running" and positive_pid?(state["MainPID"])
        %{"LoadState" => "loaded", "ActiveState" => "inactive", "SubState" => "dead"} = state when expected == :stopped ->
          unit == @target or (state["MainPID"] == "0" and state["ControlPID"] == "0")
        _ -> false
      end
    end)
  end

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
      H.Process.run(exe, ["--distribution", distro, "--user", "root", "--exec", "/usr/bin/systemctl" | args], timeout: timeout)
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end
end
