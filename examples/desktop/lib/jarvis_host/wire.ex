defmodule NookDesktop.JarvisHost.Wire do
  @moduledoc "Fixed directional authenticated wire grammar; no capture, paths or private text."
  @states %{"active" => :active, "idle" => :idle, "locked" => :locked, "unknown" => :unknown}
  def request(key, session, seq, boot, reminder) do
    body = Enum.join(["J1", "H", session, seq, boot || "-", reminder || "-"], " ")
    body <> " " <> mac(key, body) <> "\n"
  end
  def response(key, session, seq, raw) when is_binary(raw) and byte_size(raw) <= 512 do
    seq = Integer.to_string(seq)
    with true <- String.valid?(raw) and String.ends_with?(raw, "\n"),
         ["J1", "N", ^session, ^seq, boot, revision, state, engaged, paused, pair, pair_ms, accepted, proof] <-
           String.split(binary_part(raw, 0, byte_size(raw) - 1), " "),
         true <- hex?(boot, 32) and hex?(proof, 64),
         {revision, ""} when revision in 1..9_223_372_036_854_775_807 <- Integer.parse(revision),
         {:ok, state} <- Map.fetch(@states, state),
         true <- engaged in ["0", "1"] and paused in ["0", "1"],
         true <- engaged == "0" or (state == :active and paused == "0"),
         true <- pair == "-" or hex?(pair, 16),
         {pair_ms, ""} when pair_ms in 0..60_000 <- Integer.parse(pair_ms),
         true <- (pair == "-") == (pair_ms == 0),
         true <- accepted == "-" or id?(accepted),
         true <- paused == "0" or (state == :unknown and pair == "-" and accepted == "-"),
         body <- binary_part(raw, 0, byte_size(raw) - 66),
         true <- Plug.Crypto.secure_compare(mac(key, body), proof) do
      {:ok, %{boot: boot, revision: revision, state: state, engaged: engaged == "1",
        paused: paused == "1", pair: optional(pair), pair_ms: pair_ms, accepted: optional(accepted)}}
    else
      _ -> {:error, :invalid_frame}
    end
  end
  def response(_, _, _, _), do: {:error, :invalid_frame}
  # J2 is a separate presentation contract, never an activity-v1 field.
  def review_request(key, session, seq, boot, card, prior_revision) do
    payload = if card.revision == prior_revision, do: "=", else: encode(card.text)
    body = Enum.join(["J2", "H", session, seq, boot, card.state, card.revision,
      card.project || "-", card.review_revision || "-", encode(card.label), payload], " ")
    body <> " " <> mac(key, body) <> "\n"
  end

  def review_response(key, session, seq, boot, revision, raw) when is_binary(raw) and byte_size(raw) <= 512 do
    body = Enum.join(["J2", "N", session, seq, boot, revision, "accepted"], " ")
    expected = body <> " " <> mac(key, body) <> "\n"
    if byte_size(raw) == byte_size(expected) and Plug.Crypto.secure_compare(raw, expected),
      do: :ok, else: {:error, :invalid_review_ack}
  end
  def review_response(_, _, _, _, _, _), do: {:error, :invalid_review_ack}
  defp encode(""), do: "-"
  defp encode(text), do: Base.encode16(text, case: :lower)

  defp optional("-"), do: nil
  defp optional(value), do: value
  defp hex?(value, n), do: byte_size(value) == n and Regex.match?(~r/\A[0-9a-f]+\z/, value)
  def id?(value), do: is_binary(value) and byte_size(value) in 1..64 and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, value)
  def mac(key, body), do: :crypto.mac(:hmac, :sha256, key, body) |> Base.encode16(case: :lower)
end
