defmodule NookDesktop.JarvisHost.DesktopTrace do
  @moduledoc "Operational counts for the installed desktop. Only this process touches trace files."
  use GenServer, restart: :temporary

  @roles ~w(focus gap invoke blocker queue_ack)a
  @errors ~w(busy capacity unavailable timeout ack_pending invalid_page other)a
  @counters @roles ++ @errors ++ ~w(coalesced pages items disconnects)a
  @stream {"desktop", "native", "measured"}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(__MODULE__, [:named_table, :public, :set])
    config = Keyword.get(opts, :config, %{})
    dir = Keyword.get(opts, :dir, System.get_env("MENU_NOOK_TRACE_DIR"))

    flags = %{
      retain: get_in(config, [:sources, @stream, :retain_activity]) == true,
      interpret: not is_nil(get_in(config, [:live_grants, @stream, :interpret])),
      memory: not is_nil(config[:memory])
    }

    :ets.insert(__MODULE__, [
      {:configured, flags},
      {:state, :waiting},
      {:history, if(dir, do: :pending, else: :disabled)}
    ])

    if dir, do: Process.send_after(self(), :flush, 3000)

    {:ok,
     %{
       path: dir && Path.join(dir, "desktop-trace.jsonl"),
       max: Keyword.get(opts, :max_bytes, 4_194_304),
       seq: 0
     }}
  end

  def observe(%{reported_state: state, metrics: metrics, epoch: epoch, boot: boot}) do
    tray = :crypto.hash(:sha256, boot) |> binary_part(0, 8) |> Base.encode16(case: :lower)

    :ets.insert(__MODULE__, [
      {:state, state},
      {:native, metrics},
      {:epoch, epoch},
      {:tray, tray},
      {:seen_at_ms, System.system_time(:millisecond)}
    ])
  rescue
    ArgumentError -> :ok
  end

  def disconnected do
    :ets.insert(__MODULE__, {:state, :disconnected})
    count(:disconnects)
  rescue
    ArgumentError -> :ok
  end

  def source({"desktop", "native", _}, {:live, %{events: [%{role: role}]}}) when role in @roles,
    do: count(role)

  def source({"desktop", "native", "live"}, :empty), do: count(:coalesced)

  def source(@stream, {:page, size}) do
    count(:pages)
    count(:items, size)
  end

  def source({"desktop", "native", stream}, {:error, reason}) do
    code = if reason in @errors, do: reason, else: :other

    if count(code) == 1 do
      kind = if stream == "live", do: :live, else: :retained

      Jarvis.Diagnostics.emit(:source_failure, %{
        component: :native,
        kind: kind,
        status: :error,
        reason: code
      })
    end
  end

  def source(_, _), do: :ok

  defp count(key, amount \\ 1) when key in @counters do
    :ets.update_counter(__MODULE__, key, amount, {key, 0})
  rescue
    ArgumentError -> :ok
  end

  def snapshot do
    rows = Map.new(:ets.tab2list(__MODULE__))
    counts = Map.new(@counters, &{&1, Map.get(rows, &1, 0)})
    rows |> Map.drop(@counters) |> Map.put(:host, counts)
  rescue
    ArgumentError -> %{state: :unavailable}
  end

  @impl true
  def handle_info(:flush, s) do
    Process.send_after(self(), :flush, 30_000)

    case persist(s) do
      {:ok, seq} ->
        :ets.insert(__MODULE__, {:history, :ok})
        {:noreply, %{s | seq: seq}}

      _ ->
        :ets.insert(__MODULE__, {:history, :write_failed})
        {:noreply, s}
    end
  end

  defp persist(s) do
    with %{"last_seq" => seq, "events" => events} = trace <- Jarvis.Diagnostics.snapshot(256) do
      fresh = Enum.filter(events, &(&1["seq"] > s.seq))

      record =
        trace
        |> Map.take(~w(boot_id captured_at_ms last_seq))
        |> Map.merge(%{
          "desktop" => snapshot(),
          "events" => fresh,
          "missed" => seq - s.seq - length(fresh)
        })

      line = JSON.encode!(record) <> "\n"

      with :ok <- rotate(s, byte_size(line)),
           :ok <- File.write(s.path, line, [:append]),
           do: {:ok, seq}
    end
  rescue
    _ -> :error
  end

  defp rotate(s, bytes) do
    case File.stat(s.path) do
      {:ok, %{size: size}} when size + bytes > s.max -> File.rename(s.path, s.path <> ".1")
      _ -> :ok
    end
  end
end
