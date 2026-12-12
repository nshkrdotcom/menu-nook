defmodule NookDesktop.JarvisHost.SourceWorker do
  @moduledoc "One stream reader: ticket before read, committed receipt before upstream acknowledgement."
  use GenServer, restart: :temporary
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}

  @statuses [:opening, :reading, :idle, :busy, :capacity, :unavailable,
    :committed, :retired, :coverage_gap, :exhausted]
  def status?(state), do: state in @statuses

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    Process.monitor(opts.manager)
    Process.monitor(opts.gate)
    send(self(), :open)
    {:ok, Map.merge(opts, %{lease: nil, cursor: nil, adapter_state: nil})}
  end

  @impl true
  def handle_info(:open, s) do
    status(s, :opening)
    with {:ok, token} <- H.SourceManager.delegate(s.gate, s.key),
         {:ok, lease, cursor} <- Jarvis.open_source(s.gate, token),
         adapter = s.source.adapter,
         {:ok, adapter_state} <- adapter.init(s.source, s.key, cursor) do
      send(self(), :read)
      {:noreply, %{s | lease: lease, cursor: cursor, adapter_state: adapter_state}}
    else
      {:error, :busy} -> later(s, :open, 100, :busy)
      _ -> {:stop, :normal, s}
    end
  end

  def handle_info(:read, s) do
    status(s, :reading)
    case Jarvis.reserve_page(s.gate, s.lease, s.spec) do
      {:ok, ticket} ->
        result = try do
          with :ok <- Jarvis.begin_read(s.gate, ticket) do
            adapter = s.source.adapter
            case adapter.next(s.adapter_state, s.cursor, s.spec) do
              {:ok, bytes, next} -> admit_page(%{s | adapter_state: next}, ticket, bytes)
              {:ok, bytes} -> admit_page(s, ticket, bytes)
              {:idle, next} -> {:idle, %{s | adapter_state: next}}
              other -> {other, s}
            end
          else
            other -> {other, s}
          end
        after
          Jarvis.release_page(s.gate, ticket)
        end
        case result do
          {{:ok, receipt, checkpoint}, next} ->
            cursor = if receipt.next_seq >= s.cursor.next_seq do
              %{s.cursor | next_seq: receipt.next_seq,
                checkpoint: Map.get(receipt, :frontier_checkpoint, if(receipt.end_seq + 1 == receipt.next_seq, do: checkpoint, else: s.cursor.checkpoint))}
            else
              s.cursor
            end
            later(%{next | cursor: cursor}, :read, 10, receipt.status)
          {:idle, next} -> later(next, :read, 10, :idle)
          {:empty, next} -> later(next, :read, 100, :idle)
          {:exhausted, next} -> status(next, :exhausted); {:noreply, next}
          {{:error, :capacity}, next} -> later(next, :read, 1000, :capacity)
          {{:error, reason}, next} when reason in [:busy, :timeout, :unavailable, :ack_pending] -> later(next, :read, 250, :busy)
          _ -> status(s, :unavailable); {:stop, :normal, s}
        end
      {:error, :busy} -> later(s, :read, 100, :busy)
      {:error, :capacity} -> later(s, :read, 1000, :capacity)
      _ -> {:stop, :normal, s}
    end
  end
  def handle_info({:DOWN, _, :process, _, _}, s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}

  defp admit_page(s, ticket, page) do
    with {:ok, decoded} <- H.RetainedPage.decode(page, s.key, s.spec),
         {:ok, receipt} <- Jarvis.admit(s.gate, ticket, decoded.first, decoded.previous, decoded.following, decoded.items),
         true <- valid_receipt?(decoded, receipt),
         {:ok, next} <- s.source.adapter.ack(s.adapter_state, decoded, receipt) do
      {{:ok, receipt, decoded.following}, %{s | adapter_state: next}}
    else
      false -> {{:error, :receipt_conflict}, s}
      other -> {other, s}
    end
  end

  # A retired exact range is an explicit disposal instruction, not a newly
  # accepted observation. Every ordinary disposition must cover the page.
  def valid_receipt?(page, %{status: status, first_seq: first, end_seq: last, next_seq: next, dispositions: dispositions})
      when status in [:committed, :retired] and is_integer(next) and is_list(dispositions) do
    first == page.first and last == page.last and next > last and
      case {status, dispositions} do
        {:retired, []} -> true
        {:committed, rows} when rows != [] ->
          Enum.reduce_while(rows, first, fn
            %{seq: n, end_seq: stop, status: kind}, n when kind in [:accepted, :duplicate, :gap, :retired] and is_integer(stop) and stop >= n -> {:cont, stop + 1}
            _, _ -> {:halt, :conflict}
          end) == last + 1
        _ -> false
      end
  end
  def valid_receipt?(_, _), do: false

  defp later(s, message, ms, state) do
    status(s, state)
    Process.send_after(self(), message, ms)
    {:noreply, s}
  end
  defp status(s, status), do: send(s.manager, {:source_status, self(), s.key, status})
end
