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
    :retired,
    :coverage_gap,
    :rejected,
    :exhausted,
    :integrity
  ]
  def status?(state), do: state in @statuses

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    Process.monitor(opts.manager)
    Process.monitor(opts.gate)
    send(self(), :open)
    {:ok, Map.merge(opts, %{lease: nil, cursor: nil, process_key: nil, claim: nil, watch: nil, journal_watch: nil})}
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
      end
    else
      {:error, :busy} ->

        later(s, :open, 100, :busy)

      _ ->
        {:stop, :normal, s}
    end
  end

  # Stop an overloaded producer before continuing admission. The threshold
  # observes pressure when this worker runs; it does not bound queued port
  # messages while the worker is blocked on a Gate call.
  def handle_info({port, {:data, line}}, %{watch: %{port: port} = watch} = s) when is_port(port) do
    result = if H.Watchexec.pressure?(), do: :overflow, else: H.Watchexec.accept(watch, line)

    case result do
      :overflow -> stop_watch_input(s)
      {:ok, watch} ->
        if not watch.scheduled and watch.pending != [] do
          Process.send_after(self(), :watch_flush, 100)
          {:noreply, %{s | watch: %{watch | scheduled: true}}}
        else
          {:noreply, %{s | watch: watch}}
        end
    end
  end

  def handle_info({port, {:exit_status, _}}, %{watch: %{port: port}} = s),
    do: {:stop, :normal, s}

  def handle_info({port, {:exit_status, _}}, %{journal_watch: %{port: port}} = s),
    do: {:stop, :normal, s}

  def handle_info(:watch_flush, %{watch: %{port: port}} = s) when is_port(port) do
    if H.Watchexec.pressure?(), do: stop_watch_input(s), else: flush_watch(s)
  end
  def handle_info(:watch_flush, %{watch: %{port: nil}} = s), do: flush_watch(s)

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
      {:error, :busy} -> later(s, :journal_read, 250, :busy)
      {:error, :capacity} -> halt_capacity(s)
      _ ->
        status(s, :unavailable)
        {:stop, :normal, s}
    end
  end

  def handle_info({:DOWN, mon, :process, pid, _}, %{claim: %{monitor: mon, owner: pid}} = s),
    do: {:noreply, release_claim(s)}
  def handle_info({:DOWN, _, :process, _, _}, s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}

  defp stop_watch_input(s) do
    status(s, :coverage_gap)
    send(self(), :watch_flush)
    {:noreply, %{s | watch: H.Watchexec.overflow(s.watch)}}
  end

  defp flush_watch(%{watch: watch} = s) do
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
        {:ok, _cursor} when is_nil(watch.port) ->
          # The overflow gap committed. SourceManager's existing retry opens
          # a fresh producer and records its separate restart boundary.
          {:stop, :normal, s}
        {:ok, cursor} ->
          status(s, :committed)
          send(self(), :watch_flush)
          {:noreply, %{s | cursor: cursor, watch: %{watch | pending: rest, scheduled: true}}}
        {:error, :busy} ->
          status(s, if(is_nil(watch.port), do: :coverage_gap, else: :busy))
          Process.send_after(self(), :watch_flush, 250)
          {:noreply, s}
        {:error, :capacity} -> halt_capacity(s)
        _ -> {:stop, :normal, s}
      end
    end
  end

  defp halt_capacity(s) do
    status(s, :capacity)
    {:stop, {:shutdown, :capacity}, s}
  end

  # A single HTTP request claims a source's bounded read credit before its body
  # is consumed. OTel retains unacknowledged data; this path has no second queue.
  @impl true
  def handle_call({:process_claim, ref, key}, {pid, _}, %{process_key: expected, claim: nil} = s)
      when is_reference(ref) and is_binary(expected) and is_binary(key) and byte_size(key) == 64 do
    if :crypto.hash_equals(key, expected) do
      case Jarvis.reserve_page(s.gate, s.lease, s.spec, pid) do
        {:ok, ticket} ->
          # The HTTP process activates its own raw holder before read_body.
          # A call timeout cannot release the active request's credit.
          mon = Process.monitor(pid)
          status(s, :reading)
          {:reply, {:ok, s.gate, ticket, s.spec.wire},
           %{s | claim: %{ref: ref, owner: pid, monitor: mon, ticket: ticket}}}
        error -> {:reply, error, s}
      end
    else
      {:reply, {:error, :denied}, s}
    end
  end
  def handle_call({:process_claim, _, _}, _, s), do: {:reply, {:error, :busy}, s}

  def handle_call({:process_deliver, ref, body}, {pid, _}, %{claim: %{ref: ref, owner: pid, ticket: ticket}} = s) do
    result =
      case H.NativeProcess.decode(body, s.source.selection, s.spec.items) do
        {:ok, []} -> {:filtered, s.cursor}
        {:ok, events} -> commit_events(s, ticket, events, "source_utc")
        {:error, :invalid_process_payload} -> reject_process(s, ticket)
        {:error, :invalid_event} = invariant -> invariant
      end
    next = release_claim(s)
    case result do
      {:filtered, cursor} ->
        {:reply, :committed, %{next | cursor: cursor}}
      {:ok, cursor} ->
        status(s, :committed)
        {:reply, :committed, %{next | cursor: cursor}}
      {:rejected, cursor} ->
        status(s, :rejected)
        {:reply, :rejected, %{next | cursor: cursor}}
      {:error, :busy} ->
        status(s, :busy)
        {:reply, {:error, :busy}, next}
      {:error, :capacity} ->
        status(s, :capacity)
        {:stop, {:shutdown, :capacity}, {:error, :capacity}, next}
      {:error, reason} when reason in [:identity_conflict, :invalid_page, :invalid_item, :invalid_gap, :invalid_event, :replay_conflict] ->
        # A violated admission invariant is not a retryable transport failure.
        # Keep the upstream request unacknowledged and stop until owner action.
        status(s, :integrity)
        {:stop, {:shutdown, :integrity}, {:error, :integrity}, next}
      _ ->
        # Reopen the durable frontier on any uncertain commit. A response lost
        # after commit will replay with the same native identity, not a new original.
        status(s, :unavailable)
        {:stop, :normal, {:error, :unavailable}, next}
    end
  end
  def handle_call({:process_deliver, _, _}, _, s), do: {:reply, {:error, :denied}, s}

  def handle_call({:process_reject, ref}, {pid, _}, %{claim: %{ref: ref, owner: pid, ticket: ticket}} = s) do
    result = reject_process(s, ticket)
    next = release_claim(s)
    case result do
      {:rejected, cursor} ->
        status(s, :rejected)
        {:reply, :rejected, %{next | cursor: cursor}}
      {:error, :capacity} ->
        status(s, :capacity)
        {:stop, {:shutdown, :capacity}, {:error, :capacity}, next}
      _ ->
        status(s, :unavailable)
        {:stop, :normal, {:error, :unavailable}, next}
    end
  end
  def handle_call({:process_reject, _}, _, s), do: {:reply, {:error, :denied}, s}

  defp reject_process(s, ticket) do
    with {:ok, cursor} <- commit_events(s, ticket, [%{"gap" => "incomplete"}], "source_utc"),
      do: {:rejected, cursor}
  end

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

      {:ok, cursor}
    end
  end

  defp later(s, message, ms, state) do
    status(s, state)
    Process.send_after(self(), message, ms)
    {:noreply, s}
  end

  defp status(s, status), do: send(s.manager, {:source_status, self(), s.key, status})
end
