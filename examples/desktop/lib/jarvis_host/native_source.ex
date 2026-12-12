defmodule NookDesktop.JarvisHost.NativeSource do
  @moduledoc "Authenticated independent J5 native retained-delivery adapter."
  alias NookDesktop.JarvisHost, as: H
  @max 65_536
  @max_seq 9_223_372_036_854_775_807

  def init(
        %{transport: %{key: key, session: session, helper: helper}, boot: boot, epoch: epoch},
        {"desktop", "native", "measured"},
        %{generation: _}
      )
      when is_binary(key) and is_binary(session) and is_binary(helper) do
    {:ok, %{key: key, session: session, helper: helper, boot: boot, epoch: epoch}}
  end

  def init(_, _, _), do: {:error, :unavailable}

  def next(state, _cursor, spec) do
    case request(state, "read", [0, 0, 0, 0]) do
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

      _ ->
        {:error, :unavailable}
    end
  end

  def ack(state, page) do
    case request(state, "ack", [
           page.first,
           page.last - page.first + 1,
           page.length,
           page.checksum
         ]) do
      {:ok, %{status: "committed"}} -> {:ok, state}
      _ -> {:error, :ack_pending}
    end
  end

  defp request(state, verb, tail) do
    seq = System.unique_integer([:positive, :monotonic])
    data = Enum.join(["J5", "H", state.session, state.boot, state.epoch, seq, verb] ++ tail, " ")
    input = data <> " " <> H.Wire.mac(state.key, data) <> "\n"

    with {:ok, raw} <-
           H.Process.run(state.helper, ["--jarvis-observe"], input: input, timeout: 1_500) do
      response(state, seq, raw)
    end
  end

  def response(state, sequence, raw)
      when is_binary(raw) and byte_size(raw) in 65..(@max + 512)//1 do
    n = byte_size(raw) - 64

    with <<signed::binary-size(^n), mac::binary-size(64)>> <- raw,
         true <- Plug.Crypto.secure_compare(H.Wire.mac(state.key, signed), mac),
         [head, body] <- :binary.split(signed, "\n"),
         ["J5", "N", session, boot, epoch, seq, status, first, count, length, checksum] <-
           :binary.split(head, " ", [:global]),
         true <-
           session == state.session and boot == state.boot and
             epoch == Integer.to_string(state.epoch) and seq == Integer.to_string(sequence),
         true <- status in ~w(page empty committed unavailable),
         {:ok, first} <- number(first, @max_seq),
         {:ok, count} <- number(count, 4_294_967_295),
         {:ok, length} <- number(length, @max),
         {:ok, checksum} <- number(checksum, 4_294_967_295),
         true <- byte_size(body) == length,
         true <-
           if(status == "page",
             do: valid_page?(first, count, length, body, checksum),
             else: first == 0 and count == 0 and length == 0 and checksum == 0
           ) do
      {:ok, %{status: status, first: first, count: count, body: body}}
    else
      _ -> {:error, :invalid_frame}
    end
  end

  def response(_, _, _), do: {:error, :invalid_frame}

  defp number(value, max) do
    case Integer.parse(value) do
      {n, ""} when n in 0..max//1 -> if Integer.to_string(n) == value, do: {:ok, n}, else: :error
      _ -> :error
    end
  end

  defp valid_page?(first, count, length, body, checksum) do
    first > 0 and count > 0 and first + count <= @max_seq and length > 0 and
      :erlang.crc32(body) == checksum
  end
end
