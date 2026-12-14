defmodule NookDesktop.JarvisHost.NativeSource do
  @moduledoc "Authenticated J5 reader for volatile activity and independent retained pages."
  alias NookDesktop.JarvisHost, as: H
  @max 65_536
  @max_seq 9_223_372_036_854_775_807

  def init(
        %{
          transport: %{key: key, session: session, helper: helper} = transport,
          boot: boot,
          epoch: epoch,
          retain_activity: retain
        },
        {"desktop", "native", "measured"},
        %{generation: _}
      )
      when is_binary(key) and is_binary(session) and is_binary(helper) and is_boolean(retain) do
    {:ok,
     Map.merge(transport, %{
       boot: boot,
       epoch: epoch,
       verb: if(retain, do: "collect", else: "read")
     })}
  end

  def init(
        %{transport: transport, boot: boot, epoch: epoch},
        {"desktop", "native", "live"},
        %{boot: boot, epoch: epoch, next_seq: 1}
      ) do
    {:ok, Map.merge(transport, %{boot: boot, epoch: epoch, last: nil})}
  end

  def init(_, _, _), do: {:error, :unavailable}

  def next(state, %{next_seq: seq} = cursor, %{locator: :foreground} = spec) do
    with {:ok, %{status: status, first: ^seq, body: bytes}} when status in ["live", "sample"] <-
           request(state, "live", [seq, 0, 0, 0]),
         true <- byte_size(bytes) <= spec.wire,
         {:ok, ^seq, %{events: [event]} = packet} <- H.LiveSource.packet(bytes, cursor, spec),
         true <- valid_observation?(event),
         true <- status == "live" or event.role in [:focus, :gap] do
      key = {if(event.role == :gap, do: :gap, else: :focus), event.context}
      now = System.monotonic_time(:millisecond)

      case state.last do
        # A queued transition must advance the sequence even if the same
        # foreground was already sampled. Only repeated samples can coalesce.
        {^key, seen} when status == "sample" and now - seen < 30_000 -> :empty
        _ -> {:live, packet, %{state | last: {key, now}}}
      end
    else
      {:error, reason} -> {:error, reason}
      {:ok, %{status: "unavailable"}} -> {:error, :rejected_frame}
      _ -> {:error, :decode_failed}
    end
  end

  def next(state, _cursor, spec) do
    case request(state, state.verb, [0, 0, 0, 0]) do
      {:ok, %{status: "page", body: bytes, first: first, count: count}}
      when byte_size(bytes) <= spec.wire ->
        # Transport and page range must independently agree before admission.
        case H.RetainedPage.decode(bytes, {"desktop", "native", "measured"}, spec) do
          {:ok, %{first: ^first, last: last}} when last == first + count - 1 ->
            {:ok, bytes, state}

          _ ->
            {:error, :invalid_page}
        end

      {:ok, %{status: "empty"}} ->
        :empty

      {:ok, %{status: "unavailable"}} -> {:error, :rejected_frame}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :decode_failed}
    end
  end

  defp valid_observation?(%{role: :gap, context: {_, "unknown", _}, target: nil}), do: true

  defp valid_observation?(%{role: role, context: {_, window, _}, target: target})
       when role in [:focus, :invoke, :blocker, :queue_ack] do
    opaque?(window) and
      ((role == :focus and is_nil(target)) or (role != :focus and opaque?(target)))
  end

  defp valid_observation?(_), do: false

  defp opaque?(id),
    do: is_binary(id) and byte_size(id) == 32 and Regex.match?(~r/\A[0-9a-f]+\z/, id)

  def ack(state, page) do
    case request(state, "ack", [
           page.first,
           page.last - page.first + 1,
           page.length,
           page.checksum
         ]) do
      {:ok, %{status: "committed"}} -> {:ok, state}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :ack_pending}
    end
  end

  defp request(state, verb, tail) do
    seq = System.unique_integer([:positive, :monotonic])
    data = Enum.join(["J5", "H", state.session, state.boot, state.epoch, seq, verb] ++ tail, " ")
    input = data <> " " <> H.Wire.mac(state.key, data) <> "\n"

    case exchange(state, input) do
      {:ok, raw} -> response(state, seq, raw)
      {:error, :timeout} -> {:error, :timeout}
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> {:error, :transport_failed}
    end
  end

  defp exchange(%{exchange: run, key: key}, input) when is_function(run, 2), do: run.(key, input)

  defp exchange(state, input) do
    H.Process.run(state.helper, ["--jarvis-observe", state.dir], input: input, timeout: 1_500)
  end

  def response(state, sequence, raw)
      when is_binary(raw) and byte_size(raw) in 65..(@max + 512)//1 do
    n = byte_size(raw) - 64

    with <<signed::binary-size(^n), mac::binary-size(64)>> <- raw,
          :ok <- check(Plug.Crypto.secure_compare(H.Wire.mac(state.key, signed), mac), :invalid_mac),
         [head, body] <- :binary.split(signed, "\n"),
         ["J5", "N", session, boot, epoch, seq, status, first, count, length, checksum] <-
           :binary.split(head, " ", [:global]),
         :ok <- check(session == state.session and boot == state.boot and
             epoch == Integer.to_string(state.epoch) and seq == Integer.to_string(sequence), :binding_mismatch),
         true <- status in ~w(page live sample empty committed unavailable),
         {:ok, first} <- number(first, @max_seq),
         {:ok, count} <- number(count, 4_294_967_295),
         {:ok, length} <- number(length, @max),
         {:ok, checksum} <- number(checksum, 4_294_967_295),
         true <- byte_size(body) == length,
         true <-
           valid_body?(status, first, count, length, body, checksum) do
      {:ok, %{status: status, first: first, count: count, body: body}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_frame}
    end
  end

  def response(_, _, _), do: {:error, :invalid_frame}

  defp check(true, _), do: :ok
  defp check(false, reason), do: {:error, reason}

  defp number(value, max) do
    case Integer.parse(value) do
      {n, ""} when n in 0..max//1 -> if Integer.to_string(n) == value, do: {:ok, n}, else: :error
      _ -> :error
    end
  end

  defp valid_body?(status, first, count, length, _, checksum) when status in ["live", "sample"],
    do: first in 1..(@max_seq - 1) and count == 1 and length in 1..1024 and checksum == 0

  defp valid_body?("page", first, count, length, body, checksum) do
    first > 0 and count > 0 and first + count <= @max_seq and length > 0 and
      :erlang.crc32(body) == checksum
  end

  defp valid_body?(_, first, count, length, _, checksum),
    do: first == 0 and count == 0 and length == 0 and checksum == 0
end
