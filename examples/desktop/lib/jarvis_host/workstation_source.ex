defmodule NookDesktop.JarvisHost.WorkstationSource do
  @moduledoc "Host-owned producer seam. SourceWorker remains the only journal writer."
  alias NookDesktop.JarvisHost, as: H

  # SourceManager may only supply this capability after verifying the protected
  # target and producer identity. No module name or root comes from the wire.
  def init(
        %{
          selection: %{"id" => id} = selection,
          boot: boot,
          epoch: epoch,
          config: config,
          producer: {module, producer}
        },
        {_, id, _} = key,
        _cursor
      )
      when is_atom(module) and is_integer(epoch) do
    if Regex.match?(~r/\A[0-9a-f]{32}\z/, id) do
      {:ok,
       %{
         key: key,
         boot: boot,
         epoch: epoch,
         config: config,
         selection: selection,
         module: module,
         producer: producer
       }}
    else
      {:error, :unavailable}
    end
  end

  def init(_, _, _), do: {:error, :unavailable}

  def next(s, cursor, spec) do
    case H.WorkstationSpool.read(s, cursor, spec) do
      {:ok, bytes} -> {:ok, bytes, s}
      :empty -> acquire(s, cursor, spec)
      error -> error
    end
  end

  defp acquire(s, cursor, spec) do
    case next_observations(s) do
      {:local_batch, events, producer} when s.module == H.WorkstationFiles ->
        with true <- Enum.all?(events, &bound?(&1, s.selection)),
             {:ok, bytes} <- H.WorkstationSpool.seal_local_batch(s, cursor, spec, events) do
          {:ok, bytes, %{s | producer: producer}}
        else
          false -> {:error, :binding_mismatch}
          error -> error
        end

      {:batch, events, token, producer} when s.module == H.GuestFiles ->
        with true <- Enum.all?(events, &bound?(&1, s.selection)),
             {:ok, bytes} <- H.WorkstationSpool.seal_batch(s, cursor, spec, events, token) do
          {:ok, bytes, %{s | producer: producer}}
        else
          false -> {:error, :binding_mismatch}
          error -> error
        end

      {:ok, event, producer} ->
        with true <- bound?(event, s.selection),
             {:ok, bytes} <- H.WorkstationSpool.seal(s, cursor, spec, event) do
          {:ok, bytes, %{s | producer: producer}}
        else
          error ->
            rejected(s.module, producer, error)
        end

      {:idle, producer} ->
        {:idle, %{s | producer: producer}}

      other ->
        other
    end
  end

  defp next_observations(%{module: H.WorkstationFiles, selection: %{"kind" => "windows-files"}} = s),
    do: H.WorkstationFiles.next_batch(s.producer)

  defp next_observations(s), do: s.module.next(s.producer)

  defp rejected(module, producer, error) do
    if module == H.WorkstationPublisher, do: H.WorkstationPublisher.discard(producer)
    if error == false, do: {:error, :binding_mismatch}, else: error
  end

  def ack(s, page) do
    case H.WorkstationSpool.ack(s, page) do
      :ok when s.module == H.WorkstationPublisher ->
        {:ok, %{s | producer: H.WorkstationPublisher.commit(s.producer)}}

      :ok ->
        {:ok, s}

      error ->
        error
    end
  end

  defp bound?(%{"gap" => _}, _), do: true

  defp bound?(
         %{"fields" => %{"binding" => id, "environment" => binding} = f},
         %{"id" => id, "binding" => binding, "kind" => kind}
       ),
       do: kind not in ~w(powershell bash) or f["shell"] == kind

  defp bound?(_, _), do: false
end
