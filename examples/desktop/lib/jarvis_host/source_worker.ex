defmodule NookDesktop.JarvisHost.SourceWorker do
  @moduledoc "One stream reader: ticket before read, committed receipt before upstream acknowledgement."
  use GenServer, restart: :temporary

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  @statuses [
    :opening,
    :waiting,
    :reading,
    :idle,
    :busy,
    :ack_pending,
    :capacity,
    :unavailable,
    :committed,
    :volatile,
    :retired,
    :coverage_gap,
    :exhausted
  ]
  def status?(state), do: state in @statuses

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    Process.monitor(opts.manager)
    Process.monitor(opts.gate)
    send(self(), :open)
    {:ok, Map.merge(opts, %{lease: nil, cursor: nil, adapter_state: nil, process_key: nil, claim: nil, watch: nil, journal_watch: nil})}
  end

  @impl true
  def handle_info(:open, s) do
    status(s, :opening)

    with {:ok, token} <- H.SourceManager.delegate(s.gate, s.key),
         {:ok, lease, cursor} <- Jarvis.open_source(s.gate, token) do
      case elem(s.key, 2) do
        kind when kind in ~w(windows-processes ubuntu-processes) ->
          case H.NativeProcessIngress.open(s.source.selection, s.source.config) do
            {:ok, key} ->
              status(s, :idle)
              {:noreply, %{s | lease: lease, cursor: cursor, process_key: key}}
            _ -> {:stop, :normal, s}
          end
        "windows-files" ->
          case H.Watchexec.open(s.source.selection, s.source.config) do
            {:ok, watch} ->
              send(self(), :watch_flush)
              status(s, :reading)
              {:noreply, %{s | lease: lease, cursor: cursor, watch: watch}}
            _ -> {:stop, :normal, s}
          end
        "ubuntu-files" ->
          case H.JournalWatch.open(s.source.selection, cursor) do
            {:ok, watch} ->
              send(self(), :journal_read)
              {:noreply, %{s | lease: lease, cursor: cursor, journal_watch: watch}}
            _ -> {:stop, :normal, s}
          end
        _ ->
          case s.source.adapter.init(s.source, s.key, cursor) do
            {:ok, adapter_state} ->
              send(self(), :read)
              {:noreply, %{s | lease: lease, cursor: cursor, adapter_state: adapter_state}}
            error ->
              H.DesktopTrace.source(s.key, error)
              {:stop, :normal, s}
          end
      end
    else
      {:error, :busy} ->
        H.DesktopTrace.source(s.key, {:error, :busy})
        later(s, :open, 100, :busy)

      error ->
        H.DesktopTrace.source(s.key, error)
        {:stop, :normal, s}
    end
  end

  def handle_info(:read, s) do
    status(s, :waiting)

    case Jarvis.reserve_page(s.gate, s.lease, s.spec) do
      {:ok, ticket} ->
        {outcome, _} = result = read(s, ticket)
        H.DesktopTrace.source(s.key, outcome)
        schedule(result)

      {:error, :busy} ->
        H.DesktopTrace.source(s.key, {:error, :busy})
        later(s, :read, 100, :busy)

      {:error, :capacity} ->
        H.DesktopTrace.source(s.key, {:error, :capacity})
        later(s, :read, 1000, :capacity)

      _ ->
        {:stop, :normal, s}
    end
  end

  # Watchexec owns OS notifications and filtering. The only in-memory batch
  # here is bounded; excess observations are explicitly represented as a gap.
  def handle_info({port, {:data, line}}, %{watch: %{port: port} = watch} = s) do
    watch = H.Watchexec.accept(watch, line)
    if not watch.scheduled and watch.pending != [] do
      Process.send_after(self(), :watch_flush, 100)
      {:noreply, %{s | watch: %{watch | scheduled: true}}}
    else
      {:noreply, %{s | watch: watch}}
    end
  end

  def handle_info({port, {:exit_status, _}}, %{watch: %{port: port}} = s),
    do: {:stop, :normal, s}

  def handle_info(:watch_flush, %{watch: watch} = s) when is_map(watch) do
    {events, rest} = Enum.split(watch.pending, s.spec.items)
    if events == [] do
      status(s, :idle)
      {:noreply, %{s | watch: %{watch | scheduled: false}}}
    else
      result =
        case Jarvis.reserve_page(s.gate, s.lease, s.spec) do
          {:ok, ticket} ->
            try do
              with :ok <- Jarvis.begin_read(s.gate, ticket),
                do: commit_events(s, ticket, events, "observed_by_host")
            after
              Jarvis.release_page(s.gate, ticket)
            end
          error -> error
        end
      case result do
        {:ok, cursor} ->
          status(s, :committed)
          send(self(), :watch_flush)
          {:noreply, %{s | cursor: cursor, watch: %{watch | pending: rest, scheduled: true}}}
        {:error, reason} when reason in [:busy, :capacity] ->
          status(s, reason)
          Process.send_after(self(), :watch_flush, 250)
          {:noreply, s}
        _ -> {:stop, :normal, s}
      end
    end
  end

  # Journal storage owns recovery. A reader never advances its committed
  # position until the same existing Jarvis admission transaction succeeds.
  def handle_info(:journal_read, %{journal_watch: watch} = s) when is_map(watch) do
    result =
      case Jarvis.reserve_page(s.gate, s.lease, s.spec) do
        {:ok, ticket} ->
          try do
            with :ok <- Jarvis.begin_read(s.gate, ticket) do
              case H.JournalWatch.next(watch, s.spec.items) do
                {:idle, next} -> {:idle, next}
                {:ok, events, checkpoint, next} ->
                  with {:ok, cursor} <- commit_events(s, ticket, events, "source_utc", checkpoint),
                    do: {:ok, cursor, next}
                error -> error
              end
            end
          after
            Jarvis.release_page(s.gate, ticket)
          end
        error -> error
      end
    case result do
      {:ok, cursor, next} -> later(%{s | cursor: cursor, journal_watch: next}, :journal_read, 0, :committed)
      {:idle, next} -> later(%{s | journal_watch: next}, :journal_read, 1000, :idle)
      {:error, reason} when reason in [:busy, :capacity] -> later(s, :journal_read, 250, reason)
      _ ->
        status(s, :unavailable)
        {:stop, :normal, s}
    end
  end

  def handle_info({:process_expired, ref}, %{claim: %{ref: ref}} = s), do: {:noreply, release_claim(s)}
  def handle_info({:process_expired, _}, s), do: {:noreply, s}
  def handle_info({:DOWN, mon, :process, pid, _}, %{claim: %{monitor: mon, owner: pid}} = s),
    do: {:noreply, release_claim(s)}
  def handle_info({:DOWN, _, :process, _, _}, s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}

  # A single HTTP request claims a source's bounded read credit before its body
  # is consumed. OTel retains unacknowledged data; this path has no second queue.
  @impl true
  def handle_call({:process_claim, key}, {pid, _}, %{process_key: expected, claim: nil} = s)
      when is_binary(expected) and is_binary(key) and byte_size(key) == 64 do
    if :crypto.hash_equals(key, expected) do
      case Jarvis.reserve_page(s.gate, s.lease, s.spec) do
        {:ok, ticket} ->
          case Jarvis.begin_read(s.gate, ticket) do
            :ok ->
              ref = make_ref()
              mon = Process.monitor(pid)
              Process.send_after(self(), {:process_expired, ref}, 4_000)
              status(s, :reading)
              {:reply, {:ok, ref}, %{s | claim: %{ref: ref, owner: pid, monitor: mon, ticket: ticket}}}
            error ->
              Jarvis.release_page(s.gate, ticket)
              {:reply, error, s}
          end
        error -> {:reply, error, s}
      end
    else
      {:reply, {:error, :denied}, s}
    end
  end
  def handle_call({:process_claim, _}, _, s), do: {:reply, {:error, :busy}, s}

  def handle_call({:process_deliver, ref, body}, {pid, _}, %{claim: %{ref: ref, owner: pid, ticket: ticket}} = s) do
    result =
      with {:ok, events} <- H.NativeProcess.decode(body, s.source.selection, s.spec.items) do
        case events do
          [] -> {:filtered, s.cursor}
          _ -> commit_events(s, ticket, events, "source_utc")
        end
      end
    next = release_claim(s)
    case result do
      {:filtered, cursor} ->
        {:reply, :committed, %{next | cursor: cursor}}
      {:ok, cursor} ->
        status(s, :committed)
        {:reply, :committed, %{next | cursor: cursor}}
      {:error, reason} when reason in [:busy, :capacity, :invalid_page, :invalid_event, :invalid_process_payload] ->
        status(s, :busy)
        {:reply, {:error, reason}, next}
      _ ->
        # Reopen the durable frontier on any uncertain commit. A response lost
        # after commit will replay with the same native identity, not a new original.
        status(s, :unavailable)
        {:stop, :normal, {:error, :unavailable}, next}
    end
  end
  def handle_call({:process_deliver, _, _}, _, s), do: {:reply, {:error, :denied}, s}

  @impl true
  def handle_cast({:process_release, ref, pid}, %{claim: %{ref: ref, owner: pid}} = s),
    do: {:noreply, release_claim(s)}
  def handle_cast(_, s), do: {:noreply, s}

  defp release_claim(%{claim: claim} = s) do
    Process.demonitor(claim.monitor, [:flush])
    Jarvis.release_page(s.gate, claim.ticket)
    status(s, :idle)
    %{s | claim: nil}
  end

  defp commit_events(s, ticket, events, basis, checkpoint \\ nil) do
    with {:ok, page} <- H.WorkstationPage.build(s.key, s.spec, s.cursor, events, basis),
         page = if(checkpoint, do: %{page | following: checkpoint}, else: page),
         {:ok, receipt} <- Jarvis.admit(s.gate, ticket, page.first, page.previous, page.following, page.items),
         {:ok, cursor} <- Jarvis.Contracts.RetainedReceipt.advance(receipt, page, s.cursor) do
      H.DesktopTrace.source(s.key, {:page, length(page.items)})
      {:ok, cursor}
    end
  end

  defp read(s, ticket) do
    case Jarvis.begin_read(s.gate, ticket) do
      :ok ->
        status(s, :reading)

        case s.source.adapter.next(s.adapter_state, s.cursor, s.spec) do
          {:live, packet, next} -> publish_live(s, ticket, packet, next)
          {:ok, bytes, next} -> admit_page(%{s | adapter_state: next}, ticket, bytes)
          {:idle, next} -> {:idle, %{s | adapter_state: next}}
          other -> {other, s}
        end

      error ->
        {error, s}
    end
  after
    Jarvis.release_page(s.gate, ticket)
  end

  defp publish_live(s, ticket, packet, next) do
    first = s.cursor.next_seq

    case Jarvis.observe_live(s.gate, ticket, first, packet) do
      {:ok, %{status: :volatile, first_seq: ^first, next_seq: seq}} ->
        H.DesktopTrace.source(s.key, {:live, packet})
        {{:ok, :volatile}, %{s | cursor: %{s.cursor | next_seq: seq}, adapter_state: next}}

      error ->
        {error, s}
    end
  end

  defp schedule({{:ok, :volatile}, next}), do: later(next, :read, 250, :volatile)

  defp schedule({:empty, %{spec: %{locator: :foreground}} = next}),
    do: later(next, :read, 250, :idle)

  defp schedule({:idle, %{source: %{adapter: H.ContinuousSource}} = next}),
    do: later(next, :read, 250, :idle)

  defp schedule({:idle, next}), do: later(next, :read, 10, :idle)
  defp schedule({:empty, next}), do: later(next, :read, 100, :idle)

  defp schedule({:exhausted, next}) do
    status(next, :exhausted)
    {:noreply, next}
  end

  defp schedule({{:ok, status}, next}), do: later(next, :read, 10, status)
  defp schedule({{:error, :capacity}, next}), do: later(next, :read, 1000, :capacity)
  defp schedule({{:error, :unavailable}, next}), do: later(next, :read, 1000, :unavailable)
  defp schedule({{:error, :ack_pending}, next}), do: later(next, :read, 1000, :ack_pending)

  defp schedule({{:error, reason}, next})
       when reason in [
              :busy,
              :timeout,
              :transport_failed,
              :rejected_frame,
              :invalid_frame,
              :invalid_mac,
              :binding_mismatch,
              :decode_failed,
              :invalid_page
            ],
       do: later(next, :read, 250, :busy)

  defp schedule({_, s}) do
    status(s, :unavailable)
    {:stop, :normal, s}
  end

  defp admit_page(s, ticket, bytes) do
    with {:ok, page} <- H.RetainedPage.decode(bytes, s.key, s.spec),
         {:ok, receipt} <-
           Jarvis.admit(s.gate, ticket, page.first, page.previous, page.following, page.items),
         {:ok, cursor} <- Jarvis.Contracts.RetainedReceipt.advance(receipt, page, s.cursor),
         {:ok, next} <- s.source.adapter.ack(s.adapter_state, page) do
      H.DesktopTrace.source(s.key, {:page, length(page.items)})
      {{:ok, receipt.status}, %{s | adapter_state: next, cursor: cursor}}
    else
      error -> {error, s}
    end
  end

  defp later(s, message, ms, state) do
    status(s, state)
    Process.send_after(self(), message, ms)
    {:noreply, s}
  end

  defp status(s, status), do: send(s.manager, {:source_status, self(), s.key, status})
end
