defmodule NookDesktop.JarvisHost.EditorEvidence do
  @moduledoc """
  Prepare one already-authorized editor change for the fresh journal.
  The host owns the stable buffer, revision, source position and locator ref.
  This function performs no editor I/O and issues no lease or receipt.
  """
  alias Jarvis.Contracts.EvidenceIdentity
  @compile {:no_warn_undefined, EvidenceIdentity}

  def prepare(
        secret,
        scope,
        source,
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

        with {:ok, identity} <- EvidenceIdentity.item(secret, scope, source, item) do
          {:ok, %{item: item, identity: identity}}
        end
    end
  end

  def prepare(_, _, _, _), do: {:error, :invalid_change}
end
