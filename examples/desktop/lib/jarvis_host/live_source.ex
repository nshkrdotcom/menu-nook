defmodule NookDesktop.JarvisHost.LiveSource do
  @moduledoc "Redeem a stream grant and deliver bounded live activity. The reader opens its upstream only inside the callback."
  alias NookDesktop.JarvisHost.SourceManager

  def open(gate, stream) do
    with {:ok, token} <- SourceManager.delegate(gate, stream),
         {:ok, lease, binding} <- Jarvis.open_source(gate, token) do
      {:ok, %{gate: gate, lease: lease, binding: binding}}
    end
  end

  def read(%{gate: gate, lease: lease, binding: %{boot: _, epoch: _} = binding}, spec, reader) do
    with {:ok, id} <- Jarvis.reserve_page(gate, lease, spec) do
      try do
        with :ok <- Jarvis.begin_read(gate, id),
             {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= spec.wire <-
               reader.(binding),
             {:ok, first, packet} <- packet(bytes, binding, spec) do
          Jarvis.observe_live(gate, id, first, packet)
        else
          _ -> {:error, :invalid_page}
        end
      after
        Jarvis.release_page(gate, id)
      end
    end
  end

  @roles %{
    "focus" => :focus,
    "invoke" => :invoke,
    "blocker" => :blocker,
    "queue_ack" => :queue_ack,
    "frame" => :frame,
    "interaction" => :interaction,
    "gap" => :gap
  }

  def packet(bytes, %{boot: boot, epoch: epoch}, %{scope: scope, locator: locator, items: limit}) do
    with {:ok,
          %{
            "boot" => ^boot,
            "epoch" => ^epoch,
            "window" => window,
            "events" => rows,
            "first_seq" => first
          } = data}
         when map_size(data) == 5 <-
           JSON.decode(bytes),
         true <- locator == :foreground or locator == window,
         true <- is_integer(first) and first > 0,
         true <- is_list(rows) and length(rows) in 1..128 and length(rows) <= limit do
      events =
        Enum.map(rows, fn
          %{
            "ref" => ref,
            "occurrence" => occurrence,
            "role" => role,
            "target" => target,
            "observed_us" => time
          } = row
          when map_size(row) == 5 ->
            struct!(Jarvis.Core.ActivitySupport.Event,
              ref: ref,
              occurrence: occurrence,
              role: Map.fetch!(@roles, role),
              target: target,
              context: {scope, window, epoch},
              basis: :observed,
              observed_us: time
            )
        end)

      {:ok, first, %{events: events}}
    else
      _ -> {:error, :invalid_packet}
    end
  rescue
    _ -> {:error, :invalid_packet}
  end
end
