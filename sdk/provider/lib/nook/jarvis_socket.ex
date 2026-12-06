defmodule Nook.Provider.JarvisSocket do
  @moduledoc false
  @behaviour WebSock
  @interval_ms 3_000
  @deadline_ms 5_000

  @impl WebSock
  def init(config) do
    Process.flag(:sensitive, true)

    case config.handler.jarvis_stream_open(self()) do
      :ok ->
        send(self(), :poll)
        {:ok, %{handler: config.handler, sequence: 0, pending: nil}}

      _ ->
        {:stop, :unavailable, %{handler: config.handler}}
    end
  end

  @impl WebSock
  def handle_info(:poll, %{pending: nil} = state) do
    sequence = state.sequence + 1
    challenge = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    Process.send_after(self(), {:deadline, sequence}, @deadline_ms)

    push(%{type: "jarvis.poll", version: 1, sequence: sequence, challenge: challenge},
      %{state | sequence: sequence, pending: challenge})
  end

  def handle_info({:deadline, sequence}, %{sequence: sequence, pending: challenge} = state)
      when is_binary(challenge), do: {:stop, :sample_timeout, state}

  def handle_info(_, state), do: {:ok, state}

  @impl WebSock
  def handle_in({text, [opcode: :text]}, %{pending: challenge} = state)
      when byte_size(text) <= 512 and is_binary(challenge) do
    with {:ok, sample} <- JSON.decode(text),
         {:ok, {epoch, activity}} <- validate_sample(sample, state.sequence, challenge),
         {:ok, status} <- state.handler.jarvis_stream_sample(self(), epoch, activity) do
      Process.send_after(self(), :poll, @interval_ms)
      push(Map.merge(status, %{type: "jarvis.ack", version: 1, sequence: state.sequence}),
        %{state | pending: nil})
    else
      _ -> {:stop, :invalid_sample, state}
    end
  end

  def handle_in(_, state), do: {:stop, :invalid_sample, state}

  @doc false
  def validate_sample(%{"type" => "jarvis.sample", "version" => 1, "sequence" => sequence,
                        "challenge" => challenge, "epoch" => epoch, "state" => activity} = sample,
                      expected_sequence, expected_challenge)
      when sequence == expected_sequence and challenge == expected_challenge and
             is_integer(sequence) and sequence > 0 and is_binary(challenge) and byte_size(challenge) == 32 and
             map_size(sample) == 6 and is_integer(epoch) and epoch in 0..2_147_483_647 and
             activity in ["active", "idle", "paused", "unknown"] do
    {:ok, {epoch, activity}}
  end

  def validate_sample(_, _, _), do: {:error, :invalid_sample}

  defp push(payload, state), do: {:push, {:text, JSON.encode!(payload)}, state}

  @impl WebSock
  def terminate(_, state) do
    state.handler.jarvis_stream_close(self())
    :ok
  end
end
