defmodule NookDesktop.JarvisHost.Wire do
  @moduledoc "J4 authenticated private control and expiring presentation."
  @states %{
    "armed" => :armed,
    "arming" => :arming,
    "disarmed" => :disarmed,
    "locked" => :locked,
    "inactive" => :inactive,
    "unknown" => :unknown,
    "stopping" => :stopping
  }
  @metrics ~w(focus_changes hook_errors uia_errors subscribed subscription_errors status_errors invocations statuses unrecognized_status wrong_process unsupported_control protected_control invalid_identity stale actions retained overflow saved save_errors live_depth retained_depth)
  @bytes length(@metrics) * 4
  @zero String.duplicate("0", 32)
  @max 9_223_372_036_854_775_807

  def request(key, host, seq, boot, challenge, verb, epoch)
      when seq in 1..@max and verb in [:hello, :poll, :confirm_arm, :disarm] do
    true = hex?(host, 32) and hex?(challenge, 32)
    true = if verb == :hello, do: is_nil(boot), else: hex?(boot, 32) and boot != @zero
    true = if verb in [:hello, :poll], do: epoch == 0, else: epoch in 1..@max
    sign(key, ["J4", "H", host, seq, boot || @zero, challenge, verb, epoch])
  end

  def response(key, host, seq, expected, challenge, raw)
      when is_binary(raw) and byte_size(raw) in 67..512 and seq in 1..@max do
    size = byte_size(raw) - 66
    number = Integer.to_string(seq)

    with <<body::binary-size(^size), " ", proof::binary-size(64), "\n">> <- raw,
         true <- Plug.Crypto.secure_compare(mac(key, body), proof),
         ["J4", "N", ^host, ^number, boot, ^challenge, decimal, state, counts, recorder] <-
           :binary.split(body, " ", [:global]),
         true <- hex?(host, 32) and hex?(challenge, 32) and hex?(boot, 32) and boot != @zero,
         true <- is_nil(expected) or boot == expected,
         {epoch, ""} when epoch in 1..@max <- Integer.parse(decimal),
         true <- Integer.to_string(epoch) == decimal,
         true <- byte_size(counts) == @bytes * 2,
         {:ok, sample} <- Base.decode16(counts, case: :lower),
         {:ok, <<mouse::64, window::64, excluded::64, committed::64, lost::64, queued::32, oldest::32, heartbeat::32, writer::32>>} <- Base.decode16(recorder, case: :lower),
         true <- writer in 0..8,
         {:ok, mode} <- Map.fetch(@states, state) do
      metrics = Map.new(Enum.zip(@metrics, for(<<value::32 <- sample>>, do: value)))
      # Every unavailable desktop closes the gate. Preserve the cause for diagnostics.
      gate_state = if mode in [:inactive, :unknown], do: :locked, else: mode

      {:ok,
       %{boot: boot, epoch: epoch, state: gate_state, reported_state: mode, metrics: metrics,
         recorder: %{mouse_received: mouse, window_received: window, excluded: excluded,
           committed: committed, known_lost: lost, queued_bytes: queued, oldest_ms: oldest,
           heartbeat_ms: heartbeat, state: Enum.at([:waiting, :recording, :locked, :queue_pressure, :storage_fault, :space_pressure, :hook_fault, :schema_fault, :stopped], writer)}}}
    else
      _ -> {:error, :invalid_frame}
    end
  end

  def response(_, _, _, _, _, _), do: {:error, :invalid_frame}

  def review_request(key, host, seq, frame, challenge, card) do
    tail =
      if card.state == "ready" do
        [card.project || "-", card.review_revision || "-", encode(card.label), encode(card.text)]
      else
        ["-", "-", "-", "-"]
      end

    sign(
      key,
      [
        "J4",
        "H",
        host,
        seq,
        frame.boot,
        challenge,
        "card",
        frame.epoch,
        card.state,
        card.revision
      ] ++ tail
    )
  end

  def review_response(key, host, seq, frame, challenge, revision, raw) do
    expected =
      sign(key, [
        "J4",
        "N",
        host,
        seq,
        frame.boot,
        challenge,
        frame.epoch,
        "card",
        revision,
        "accepted"
      ])

    if is_binary(raw) and byte_size(raw) == byte_size(expected) and
         Plug.Crypto.secure_compare(raw, expected), do: :ok, else: {:error, :invalid_review_ack}
  end

  defp sign(key, fields) do
    body = Enum.join(fields, " ")
    body <> " " <> mac(key, body) <> "\n"
  end

  defp encode(""), do: "-"
  defp encode(text), do: Base.encode16(text, case: :lower)

  defp hex?(value, n),
    do: is_binary(value) and byte_size(value) == n and Regex.match?(~r/\A[0-9a-f]+\z/, value)

  def id?(value),
    do:
      is_binary(value) and byte_size(value) in 1..64 and
        Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, value)

  def mac(key, body), do: :crypto.mac(:hmac, :sha256, key, body) |> Base.encode16(case: :lower)
end
