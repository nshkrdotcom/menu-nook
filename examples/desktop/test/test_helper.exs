ExUnit.start(exclude: [:real_checkout])
{:ok, _} = Application.ensure_all_started(:phoenix)

if Mix.target() == :host do
  defmodule NookDesktop.ControlFixture do
    alias NookDesktop.JarvisHost, as: H

    def digest(code),
      do: :crypto.hash(:sha256, code) |> binary_part(0, 16) |> Base.encode16(case: :lower)

    def pair do
      code = H.id()
      frame = %{boot: String.duplicate("b", 32), state: :disarmed, epoch: 1, pair: digest(code)}
      :ok = H.Session.observe(frame, nil)
      result = H.Session.pair(code)
      :ok = H.Session.observe(frame, nil)
      {:error, :unauthenticated} = H.Session.pair(code)
      result
    end

    def exchange(code, parent) do
      boot = H.id()

      fn key, request ->
        ["J4", "H", host, seq, _, challenge, _, _, _] = String.split(request, " ")
        body = "J4 N #{host} #{seq} #{boot} #{challenge} 1 disarmed #{digest(code)}"
        send(parent, :poll_seen)
        {:ok, body <> " " <> H.Wire.mac(key, body) <> "\n"}
      end
    end
  end
end
