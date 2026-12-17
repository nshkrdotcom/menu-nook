defmodule NookDesktop.JarvisHost.ContinuousSource do
  @moduledoc "SourceWorker adapter for enrolled native content, vision, WSL and audio."

  # TODO(sprint): resolve the opaque selection only through protected host
  # settings; bind the native worker and producer cursor to the current arm.
  # Extend authenticated J5/JD4 (or one versioned successor) per stream, with
  # explicit reservation before materialization. Never reuse measured ACKs.
  def init(%{selection: selection, boot: boot, epoch: epoch, transport: %{key: secret, session: session} = transport}, key, cursor)
      when is_map(selection) and is_binary(boot) and is_integer(epoch) and is_binary(secret) and byte_size(secret) == 64 and is_binary(session) do
    {:ok, %{selection: selection, boot: boot, epoch: epoch, transport: transport,
      key: key, cursor: cursor}}
  end
  def init(_, _, _), do: {:error, :unavailable}

  # Return only complete, authenticated bounded RetainedPage bytes, an explicit
  # gap, or unavailable. No capture, subprocess, or ACK is implemented yet.
  def next(_state, _cursor, _spec), do: {:error, :unavailable}

  # TODO(sprint): exact stream/page/checkpoint/CRC receipt after Journal commit.
  def ack(_state, _page), do: {:error, :ack_pending}
end
