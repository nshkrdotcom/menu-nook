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

  def handle_info({:DOWN, _, :process, _, _}, s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}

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

  defp schedule({:idle, %{adapter_state: %{local: %{module: H.GuestFiles}}} = next}),
    do: later(next, :read, 2_000, :idle)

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
