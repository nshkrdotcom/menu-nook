defmodule NookDesktop.JarvisHost.NativeProcess do
  @moduledoc "Normalize selected native process originals, without retaining arguments or raw payloads."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation, as: W

  @max_bytes 524_288
  def max_bytes, do: @max_bytes

  @sysmon "Microsoft-Windows-Sysmon/Operational"
  @event_namespace ~c"http://schemas.microsoft.com/win/2004/08/events/event"
  @data_names ~w(User Image CurrentDirectory ProcessGuid ParentProcessGuid ProcessId ProcessName Status SubjectUserSid)
  @system_names ~w(Channel Computer EventID EventRecordID)

  # The bearer and exact selection are supplied by the host, not the telemetry.
  # Tetragon exports the boot/namespace identity in its native node_name.
  # Native process namespace inodes must independently agree with it.
  def decode(bytes, selection, limit) when is_binary(bytes) and byte_size(bytes) in 1..@max_bytes do
    with {:ok, %{"resourceLogs" => resources}} when is_list(resources) <- JSON.decode(bytes),
         {:ok, records} <- records(resources, limit) do
      records
      |> Enum.reduce_while({:ok, []}, fn {body, attrs}, {:ok, events} ->
        case normalize(selection, body, attrs) do
          {:ok, event} -> {:cont, {:ok, [event | events]}}
          :outside -> {:cont, {:ok, events}}
          {:error, :invalid_process_payload} -> {:cont, {:ok, [%{"gap" => "incomplete"} | events]}}
          {:error, :invalid_event} = invariant -> {:halt, invariant}
        end
      end)
      |> case do
        {:ok, events} -> {:ok, Enum.reverse(events)}
        error -> error
      end
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  def decode(_, _, _), do: {:error, :invalid_process_payload}

  # Validate the envelope separately. A malformed row body in a bounded
  # envelope is a gap; malformed framing or an over-limit batch is rejected.
  defp records(resources, limit) do
    try do
      rows =
        for resource <- resources,
            scope <- scopes(resource),
            row <- log_rows(scope) do
          attrs = resource |> Map.get("resource", %{}) |> resource_attributes()
          {if(is_map(row), do: row["body"], else: nil), attrs}
        end

      if length(rows) in 1..limit, do: {:ok, rows}, else: {:error, :invalid_process_payload}
    catch
      :invalid_otlp_envelope -> {:error, :invalid_process_payload}
    end
  end

  defp scopes(%{"scopeLogs" => scopes}) when is_list(scopes), do: scopes
  defp scopes(_), do: throw(:invalid_otlp_envelope)
  defp log_rows(%{"logRecords" => rows}) when is_list(rows), do: rows
  defp log_rows(_), do: throw(:invalid_otlp_envelope)

  defp resource_attributes(resource) when is_map(resource) do
    case attributes(Map.get(resource, "attributes", [])) do
      {:ok, attrs} -> attrs
      :error -> throw(:invalid_otlp_envelope)
    end
  end
  defp resource_attributes(_), do: throw(:invalid_otlp_envelope)

  defp attributes(values) when is_list(values) do
    pairs = for %{"key" => key, "value" => value} <- values, is_binary(key), do: {key, value}
    attrs = Map.new(pairs)
    if length(pairs) == length(values) and length(pairs) == map_size(attrs), do: {:ok, attrs}, else: :error
  end
  defp attributes(_), do: :error

  defp normalize(%{"kind" => "windows-processes"} = selection, %{"stringValue" => xml}, _) do
    with {:ok, native} <- native_xml(xml) do
      windows(selection, native)
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp normalize(%{"kind" => "ubuntu-processes"} = selection, body, attrs) do
    with {:ok, record} when is_map(record) <- json_body(body) do
      linux(selection, record, attrs)
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp normalize(%{"kind" => kind}, _, _) when kind in ~w(windows-processes ubuntu-processes),
    do: {:error, :invalid_process_payload}

  defp json_body(%{"stringValue" => value}) when is_binary(value), do: JSON.decode(value)
  defp json_body(%{"kvlistValue" => %{"values" => _}} = value) do
    try do
      {:ok, unwrap(value, 0)}
    catch
      :invalid_otlp_value -> {:error, :invalid_process_payload}
    end
  end
  defp json_body(_), do: {:error, :invalid_process_payload}

  defp unwrap(_, depth) when depth > 12, do: throw(:invalid_otlp_value)
  defp unwrap(%{"stringValue" => s}, _) when is_binary(s), do: s
  defp unwrap(%{"intValue" => n}, _) do
    case n do
      value when is_integer(value) and value in -9_223_372_036_854_775_808..9_223_372_036_854_775_807 -> value
      value when is_binary(value) and byte_size(value) in 1..20 ->
        case Integer.parse(value) do
          {i, ""} when i in -9_223_372_036_854_775_808..9_223_372_036_854_775_807 -> i
          _ -> throw(:invalid_otlp_value)
        end
      _ -> throw(:invalid_otlp_value)
    end
  end
  defp unwrap(%{"boolValue" => b}, _) when is_boolean(b), do: b
  defp unwrap(%{"doubleValue" => n}, _) when is_number(n), do: n
  defp unwrap(%{"kvlistValue" => %{"values" => values}}, depth) do
    case attributes(values) do
      {:ok, attrs} -> Map.new(attrs, fn {key, value} -> {key, unwrap(value, depth + 1)} end)
      :error -> throw(:invalid_otlp_value)
    end
  end
  defp unwrap(%{"arrayValue" => %{"values" => values}}, depth) when is_list(values),
    do: Enum.map(values, &unwrap(&1, depth + 1))
  defp unwrap(_, _), do: throw(:invalid_otlp_value)

  # xmerl's SAX parser supplies element names as charlists, not new atoms.
  # Native XML must have no declarations/DTDs, comments or custom entities.
  # Only fixed System/EventData fields enter the normalized map.
  def native_xml(xml) when is_binary(xml) and byte_size(xml) in 1..65_536 do
    if String.valid?(xml) and not String.contains?(xml, ["<!", <<0>>]) do
      initial = %{stack: [], field: nil, values: %{}, valid: true, root: false}
      case :xmerl_sax_parser.stream(xml, event_fun: &xml_event/3, event_state: initial) do
        {:ok, %{stack: [], field: nil, values: values, valid: true, root: true}, rest} ->
          if String.trim(to_string(rest)) == "", do: {:ok, values}, else: {:error, :invalid_native_xml}
        _ -> {:error, :invalid_native_xml}
      end
    else
      {:error, :invalid_native_xml}
    end
  rescue
    _ -> {:error, :invalid_native_xml}
  catch
    _, _ -> {:error, :invalid_native_xml}
  end
  def native_xml(_), do: {:error, :invalid_native_xml}

  defp xml_event({:startElement, uri, local, _, attrs}, _, state) do
    name = to_string(local)
    path = state.stack ++ [name]
    state = %{state | stack: path, valid: state.valid and is_nil(state.field)}
    cond do
      path == ["Event"] -> %{state | root: uri == @event_namespace and not state.root}
      uri != @event_namespace -> %{state | valid: false}
      path == ["Event", "System", "Provider"] -> add_xml(state, "Provider", attr(attrs, "Name"))
      path == ["Event", "System", "TimeCreated"] -> add_xml(state, "TimeCreated", attr(attrs, "SystemTime"))
      length(path) == 3 and Enum.take(path, 2) == ["Event", "System"] and name in @system_names ->
        %{state | field: {path, name, ""}}
      path == ["Event", "EventData", "Data"] and attr(attrs, "Name") in @data_names ->
        %{state | field: {path, attr(attrs, "Name"), ""}}
      true -> state
    end
  end
  defp xml_event({:characters, chars}, _, %{field: {path, name, value}, stack: path} = state) do
    next = value <> to_string(chars)
    if byte_size(next) <= 4096, do: %{state | field: {path, name, next}}, else: %{state | valid: false}
  end
  defp xml_event({:endElement, _, _, _}, _, %{stack: path, field: {path, name, value}} = state) do
    add_xml(%{state | stack: Enum.drop(path, -1), field: nil}, name, value)
  end
  defp xml_event({:endElement, _, _, _}, _, state), do: %{state | stack: Enum.drop(state.stack, -1)}
  defp xml_event(_, _, state), do: state

  defp attr(attrs, name) do
    values = for {_, _, key, value} <- attrs, to_string(key) == name, do: to_string(value)
    case values do
      [value] -> value
      _ -> nil
    end
  end
  defp add_xml(state, name, value) do
    if is_binary(value) and not Map.has_key?(state.values, name),
      do: put_in(state.values[name], value), else: %{state | valid: false}
  end

  defp windows(%{"target" => target} = selection, native) do
    with channel when is_binary(channel) <- native["Channel"],
         provider when is_binary(provider) <- native["Provider"],
         computer when is_binary(computer) and byte_size(computer) in 1..255 <- native["Computer"],
         id when is_integer(id) <- uint(native["EventID"], 65_535),
         record when is_integer(record) and record > 0 <- uint(native["EventRecordID"], 9_223_372_036_854_775_807),
         {:ok, time} <- utc(native["TimeCreated"]) do
      session = hash(["windows", String.downcase(computer)])
      native_id = hash([session, String.downcase(channel), record, native["TimeCreated"]])
      cond do
        String.downcase(channel) == String.downcase(@sysmon) and provider == "Microsoft-Windows-Sysmon" and id in [1, 5] ->
          with {:ok, account} <- account(native["User"]) do
            if account == String.downcase(target["account"]),
              do: sysmon(selection, native, id, session, native_id, time), else: :outside
          end
        String.downcase(channel) == "security" and provider == "Microsoft-Windows-Security-Auditing" and id == 4689 ->
          with {:ok, sid} <- sid(native["SubjectUserSid"]) do
            if sid == target["sid"],
              do: audit(selection, native, session, native_id, time), else: :outside
          end
        true -> {:error, :invalid_process_payload}
      end
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp account(value) when is_binary(value) and byte_size(value) in 3..256 do
    case String.split(value, "\\") do
      [domain, user] ->
        if Enum.all?([domain, user], fn s ->
             s != "" and String.trim(s) == s and s != "-" and
               not Regex.match?(~r/[\x00-\x1f\x7f\/:*?"<>|]/, s)
           end), do: {:ok, String.downcase(value)}, else: {:error, :invalid_process_payload}
      _ -> {:error, :invalid_process_payload}
    end
  end
  defp account(_), do: {:error, :invalid_process_payload}

  defp sid(value) when is_binary(value) and byte_size(value) <= 184 do
    case String.split(value, "-") do
      ["S", "1", authority | parts] when length(parts) in 1..15 ->
        # SID revision 1, 48-bit identifier authority and uint32 subauthorities.
        if decimal?(authority, 281_474_976_710_655) and
             Enum.all?(parts, &decimal?(&1, 4_294_967_295)) and value != "S-1-0-0",
          do: {:ok, value}, else: {:error, :invalid_process_payload}
      _ -> {:error, :invalid_process_payload}
    end
  end
  defp sid(_), do: {:error, :invalid_process_payload}

  defp decimal?(value, max) do
    Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, value) and is_integer(uint(value, max))
  end

  defp sysmon(selection, native, id, session, native_id, time) do
    with {:ok, execution} <- guid(native["ProcessGuid"], session),
         {:ok, image, executable} <- image(native["Image"], "windows"),
         pid when is_integer(pid) and pid > 0 <- uint(native["ProcessId"], 4_294_967_295),
         {:ok, extra} <- sysmon_details(id, native, session, selection["target"]) do
      fields = Map.merge(extra, %{"platform" => "windows", "execution" => execution, "pid" => pid,
        "image" => image, "executable" => executable, "mechanism" => "sysmon"})
      event(selection, session, native_id, time, fields)
    else
      _ -> {:error, :invalid_process_payload}
    end
  end
  defp sysmon_details(5, _, _, _), do: {:ok, %{"operation" => "terminate"}}
  defp sysmon_details(1, native, session, target) do
    fields = %{"operation" => "start"}
    fields = case guid(native["ParentProcessGuid"], session) do
      {:ok, parent} -> Map.put(fields, "parent_execution", parent)
      _ -> fields
    end
    fields = case windows_path(native["CurrentDirectory"]) do
      cwd when is_binary(cwd) -> directory(Map.put(fields, "cwd", W.digest(String.downcase(cwd))), cwd, target["project_root"], "windows")
      _ -> fields
    end
    {:ok, fields}
  end

  defp audit(selection, native, session, native_id, time) do
    with {:ok, image, executable} <- image(native["ProcessName"], "windows"),
         pid when is_integer(pid) and pid > 0 <- uint(native["ProcessId"], 4_294_967_295),
         code when is_integer(code) <- uint(native["Status"], 4_294_967_295) do
      event(selection, session, native_id, time, %{"platform" => "windows", "operation" => "exit_status",
        "pid" => pid, "image" => image, "executable" => executable, "exit_code" => code,
        "mechanism" => "windows-audit"})
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp linux(%{"target" => target} = selection, record, attrs) do
    with %{"stringValue" => distro} <- attrs["jarvis.distribution"],
         true <- distro == target["distribution"],
         node when is_binary(node) and byte_size(node) <= 64 <- record["node_name"],
         [_, boot, pid_text, mnt_text] <- Regex.run(~r/\A([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})_([1-9][0-9]*)_([1-9][0-9]*)\z/, node),
         pid_ns when is_integer(pid_ns) and pid_ns > 0 <- uint(pid_text, 4_294_967_295),
         mnt_ns when is_integer(mnt_ns) and mnt_ns > 0 <- uint(mnt_text, 4_294_967_295),
         {:ok, time} <- utc(record["time"]),
         {:ok, op, payload} <- linux_payload(record),
         %{"process" => %{"uid" => uid, "pid" => pid, "cwd" => cwd,
           "ns" => %{"pid" => %{"inum" => ^pid_ns}, "mnt" => %{"inum" => ^mnt_ns}}} = p} <- payload,
         true <- is_integer(uid) and uid in 0..4_294_967_295,
         true <- is_integer(pid) and pid in 1..4_294_967_295,
         true <- linux_path?(cwd) do
      if uid == target["uid"] and linux_scope?(target["root"], cwd) do
        session = hash(["wsl", distro, boot, pid_ns, mnt_ns])
        linux_event(selection, p, payload, op, session, time)
      else
        :outside
      end
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp linux_payload(%{"process_exec" => p} = record) when is_map(p) and not is_map_key(record, "process_exit"),
    do: {:ok, "start", p}
  defp linux_payload(%{"process_exit" => p} = record) when is_map(p) and not is_map_key(record, "process_exec"),
    do: {:ok, "terminate", p}
  defp linux_payload(_), do: {:error, :invalid_process_payload}

  defp linux_event(selection, p, payload, op, session, time) do
    with native when is_binary(native) and byte_size(native) in 1..1024 <- p["exec_id"],
         {:ok, image, executable} <- image(p["binary"], "wsl"),
         pid when is_integer(pid) and pid > 0 <- uint(p["pid"], 4_294_967_295),
         {:ok, details} <- linux_details(op, payload),
         {:ok, parent} <- linux_parent(p, payload) do
      execution = hash([session, native])
      native_id = hash([session, native, op, time])
      fields = Map.merge(details, %{"operation" => op, "platform" => "wsl", "mechanism" => "tetragon",
        "execution" => execution, "pid" => pid, "image" => image, "executable" => executable,
        "cwd" => W.digest(p["cwd"])})
      fields = if is_binary(parent),
        do: Map.put(fields, "parent_execution", hash([session, parent])), else: fields
      event(selection, session, native_id, time, directory(fields, p["cwd"], selection["target"]["root"], "wsl"))
    else
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp linux_parent(p, payload) do
    parent = p["parent_exec_id"] ||
      case payload["parent"] do
        %{"exec_id" => id} -> id
        _ -> nil
      end
    case parent do
      nil -> {:ok, nil}
      "" -> {:ok, nil}
      id when is_binary(id) and byte_size(id) in 1..1024 -> {:ok, id}
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp linux_details("start", _), do: {:ok, %{}}
  defp linux_details("terminate", payload) do
    # Tetragon proto3 omits zero status. A signal is not a Unix exit code.
    case payload["signal"] do
      signal when is_binary(signal) and signal != "" ->
        if W.signal?(signal), do: {:ok, %{"signal" => signal}}, else: {:error, :invalid_process_payload}
      s when s in [nil, ""] ->
        case Map.get(payload, "status", 0) do
          n when is_integer(n) and n in 0..255 -> {:ok, %{"exit_code" => n}}
          _ -> {:error, :invalid_process_payload}
        end
      _ -> {:error, :invalid_process_payload}
    end
  end

  defp event(selection, session, native_id, time, fields) do
    {:ok, ctx} = H.WorkstationProbe.context(selection, session, fields["execution"] || native_id, fields["mechanism"])
    event = %{"id" => native_id, "occurred_us" => time, "fields" => Map.merge(Map.put(fields, "native_event", native_id), ctx.fields)}
    with :ok <- H.WorkstationPage.validate_process_event(selection["id"], event), do: {:ok, event}
  end

  defp hash(value), do: W.digest(JSON.encode!(value))
  defp guid(value, session) when is_binary(value) do
    v = String.downcase(value)
    if Regex.match?(~r/\A\{[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}\z/, v) and
      v != "{00000000-0000-0000-0000-000000000000}", do: {:ok, hash([session, v])}, else: :error
  end
  defp guid(_, _), do: :error

  defp image(value, platform) when is_binary(value) and byte_size(value) in 1..2048 do
    normalized = if platform == "windows", do: String.replace(value, "\\", "/") |> String.downcase(), else: value
    exe = normalized |> String.split("/") |> List.last()
    if is_binary(exe) and byte_size(exe) in 1..256 and not String.contains?(exe, [":", "\\"]) and
      String.valid?(normalized) and not Regex.match?(~r/[\x00-\x1f\x7f]/, normalized),
      do: {:ok, W.digest(normalized), exe}, else: :error
  end
  defp image(_, _), do: :error

  def windows_path(value) when is_binary(value) and byte_size(value) in 3..1024 do
    path = String.replace(value, "\\", "/")
    path = if byte_size(path) == 3, do: path, else: String.trim_trailing(path, "/")
    if Regex.match?(~r/\A[A-Za-z]:\/[^:]*\z/, path) and not Regex.match?(~r/[\x00-\x1f\x7f]/, path) and
       (byte_size(path) == 3 or Enum.all?(Enum.drop(String.split(path, "/"), 1), &(&1 not in ["", ".", ".."] and not String.ends_with?(&1, [".", " "])))),
      do: path, else: nil
  end
  def windows_path(_), do: nil

  defp linux_path?(cwd) when is_binary(cwd) and byte_size(cwd) in 1..1024 do
    String.valid?(cwd) and String.starts_with?(cwd, "/") and
      not Regex.match?(~r/[\x00-\x1f\x7f]/, cwd) and not String.contains?(cwd, "//") and
      (cwd == "/" or
         Enum.all?(String.split(String.trim_leading(cwd, "/"), "/"), &(&1 not in ["", ".", ".."])) )
  end
  defp linux_path?(_), do: false

  defp linux_scope?(root, cwd), do: cwd == root or String.starts_with?(cwd, root <> "/")

  defp directory(fields, cwd, root, "windows") do
    if is_binary(root) and windows_path(root) do
      parent = String.split(windows_path(root), "/", trim: true)
      child = String.split(cwd, "/", trim: true)
      if length(child) > length(parent) and Enum.map(Enum.take(child, length(parent)), &String.downcase/1) == Enum.map(parent, &String.downcase/1),
        do: relative(fields, Enum.drop(child, length(parent)) |> Enum.join("/")), else: fields
    else
      fields
    end
  end
  defp directory(fields, cwd, root, "wsl") do
    if String.starts_with?(cwd, root <> "/"), do: relative(fields, binary_part(cwd, byte_size(root) + 1, byte_size(cwd) - byte_size(root) - 1)), else: fields
  end
  defp relative(fields, path) do
    # Retain only relative, non-hidden directory labels.
    if byte_size(path) in 1..512 and not String.contains?(path, [":", "\\"]) and
       Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."] and not String.starts_with?(&1, "."))),
      do: Map.put(fields, "directory", path), else: fields
  end

  defp uint(value, max) when is_integer(value) and value >= 0 and value <= max, do: value
  defp uint(value, max) when is_binary(value) and byte_size(value) in 1..20 do
    case Regex.run(~r/\A(0[xX])?([0-9a-fA-F]+)\z/, value) do
      [_, "", digits] -> case Integer.parse(digits, 10) do {n, ""} -> uint(n, max); _ -> nil end
      [_, _, digits] -> case Integer.parse(digits, 16) do {n, ""} -> uint(n, max); _ -> nil end
      _ -> nil
    end
  end
  defp uint(_, _), do: nil

  defp utc(value) when is_binary(value) and byte_size(value) in 20..40 do
    with true <- String.ends_with?(value, "Z"),
         shortened = Regex.replace(~r/(\.\d{6})\d+Z\z/, value, "\\1Z"),
         {:ok, at, 0} <- DateTime.from_iso8601(shortened),
         us when us >= 0 <- DateTime.to_unix(at, :microsecond) do
      {:ok, us}
    else
      _ -> {:error, :invalid_process_payload}
    end
  end
  defp utc(_), do: {:error, :invalid_process_payload}
end
