defmodule NookDesktop.JarvisHost.WorkstationProbe do
  @moduledoc "Minimal common normalization for trusted, already scoped probe metadata."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation

  def context(
        %{"id" => id, "binding" => environment, "kind" => kind},
        session,
        resource,
        mechanism
      )
      when is_binary(session) and is_binary(resource) and is_binary(mechanism) do
    with {:ok, rep} <- Workstation.representation(kind) do
      {:ok,
       %{
         representation: rep,
         fields: %{
           "binding" => id,
           "environment" => environment,
           "session" => session,
           "resource" => resource,
           "mechanism" => mechanism,
           "coverage" => "partial"
         }
       }}
    end
  end

  # Trusted local adapter only. External records are validated against the
  # exact enrolled target first. Unknown fields are rejected by WorkstationPage.
  def event(ctx, fields, text \\ nil) when is_map(fields) do
    %{
      "id" => H.id(),
      "occurred_us" => System.system_time(:microsecond),
      "fields" => Map.merge(fields, ctx.fields),
      "text" => text
    }
  end

  # Accept only a user-approved gh JSON result, not arbitrary command output.
  def gh_result(%{"number" => number, "state" => state}, operation)
      when is_integer(number) and number > 0 and operation in ~w(pr issue) do
    case state do
      value when value in ["OPEN", "CLOSED", "MERGED"] ->
        {:ok,
         %{
           "operation" => operation,
           "object" => Integer.to_string(number),
           "state" => value,
           "outcome" => "unknown"
         }}

      _ ->
        {:error, :invalid_result}
    end
  end

  def gh_result(_, _), do: {:error, :invalid_result}

  def run_result(status) when is_integer(status) and status in -2_147_483_648..2_147_483_647,
    do: %{
      "operation" => "result",
      "exit_code" => status,
      "outcome" => if(status == 0, do: "success", else: "failure")
    }

  # The direct agent adapters should map only documented event names and IDs;
  # no transcript, hidden prompt, tool arguments, or private output by default.
  def codex_kind(%{"type" => type}) do
    case type do
      "thread.started" -> {:ok, "open"}
      "turn.started" -> {:ok, "turn"}
      "turn.completed" -> {:ok, "result"}
      "turn.failed" -> {:ok, "result"}
      "item.started" -> {:ok, "tool"}
      "item.completed" -> {:ok, "result"}
      _ -> {:error, :unsupported_event}
    end
  end

  def codex_kind(_), do: {:error, :invalid_event}
end
