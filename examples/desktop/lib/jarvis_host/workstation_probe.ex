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

end
