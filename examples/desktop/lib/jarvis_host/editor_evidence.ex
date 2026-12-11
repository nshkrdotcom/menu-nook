defmodule NookDesktop.JarvisHost.EditorEvidence do
  @moduledoc """
  Prepare one already-authorized editor change for the fresh journal.
  The host owns the stable buffer, revision, source position and locator ref.
  read/6 opens the source only under a current ticket. prepare/4 is pure.
  """
  alias Jarvis.Contracts.EvidenceIdentity
  @compile {:no_warn_undefined, [Jarvis, EvidenceIdentity]}

  def read(%{gate: gate, lease: lease}, spec, seq, previous, following, fetch)
      when is_function(fetch, 0) do
    with {:ok, ticket} <- Jarvis.reserve_page(gate, lease, spec) do
      try do
        with :ok <- Jarvis.begin_read(gate, ticket),
             {:ok, change} <- fetch.(),
             true <- :erlang.external_size(change) <= spec.wire,
             {:ok, item} <- build(change) do
          Jarvis.retain_editor(gate, ticket, seq, previous, following, item)
        else
          _ -> {:error, :invalid_change}
        end
      after
        Jarvis.release_page(gate, ticket)
      end
    end
  end

  def prepare(secret, scope, source, change) do
    with {:ok, item} <- build(change),
         {:ok, identity} <- EvidenceIdentity.item(secret, scope, source, item) do
      {:ok, %{item: item, identity: identity}}
    end
  end

  defp build(
        %{
          buffer: buffer,
          revision: rev,
          resource: resource,
          domain: domain,
          position: pos,
          occurred_us: time,
          text: text
        } = change
      )
      when map_size(change) == 7 and is_integer(time) and is_binary(text) and
             byte_size(text) <= 65_536 do
    cond do
      not Code.ensure_loaded?(EvidenceIdentity) ->
        {:error, :unavailable}

      not String.valid?(text) ->
        {:error, :invalid_text}

      true ->
        item =
          struct!(EvidenceIdentity,
            kind: "editor.change",
            schema: 1,
            upstream_key: buffer,
            upstream_rev: rev,
            representation: "editor.text",
            origins: [[domain, pos, pos, nil, time, time + 1]],
            resource: resource,
            occurred_us: time,
            time_basis: "source_utc",
            uncertainty_us: nil,
            fields: %{},
            parts: [
              %{
                key: "text",
                media: "text/plain",
                fidelity: "source_text",
                bytes: text,
                extent: nil
              }
            ]
          )

        {:ok, item}
    end
  end

  defp build(_), do: {:error, :invalid_change}
end
