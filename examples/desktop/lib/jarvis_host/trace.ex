defmodule NookDesktop.JarvisHost.Trace do
  @moduledoc "Safe operational trace adapter. Optional Jarvis dependency; never inspect private state."
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis.Diagnostics}

  def id, do: H.id()
  def emit(event, fields \\ %{}) do
    if Code.ensure_loaded?(Jarvis.Diagnostics), do: Jarvis.Diagnostics.emit(event, fields)
    :ok
  end
  def exception(event, error, stack, fields) do
    if Code.ensure_loaded?(Jarvis.Diagnostics), do: Jarvis.Diagnostics.exception(event, error, stack, fields)
    :ok
  end
  def with_context(fields, fun) do
    if Code.ensure_loaded?(Jarvis.Diagnostics), do: Jarvis.Diagnostics.with_context(fields, fun), else: fun.()
  end
  def outcome(:ok), do: %{status: :ok}
  def outcome({:ok, _}), do: %{status: :ok}
  def outcome({:error, reason}), do: %{status: :error, reason: reason}
  def outcome(_), do: %{status: :unexpected_result}

  def snapshot(limit \\ 256) do
    if Code.ensure_loaded?(Jarvis.Diagnostics) do
      processes = for {label, name} <- [{"runtime", NookDesktop.Jarvis}, {"checkout", H.Checkout},
          {"registry", H.Registry}, {"activity", H.Activity}, {"session", H.Session},
          {"trace", Jarvis.Diagnostics}], into: %{}, do: {label, Jarvis.Diagnostics.process_health(name)}
      Jarvis.Diagnostics.snapshot(limit) |> Map.put("processes", processes)
    else
      %{"available" => false, "reason" => "jarvis_dependency_unavailable"}
    end
  end

  # Disposable fixture failures are printed before their supervisor stops.
  # Nothing here reads SQLite, raw model responses or work-sample text.
  def print do
    snapshot = snapshot(128)
    IO.puts("JARVIS_TRACE_BEGIN")
    IO.puts(JSON.encode!(Map.delete(snapshot, "events")))
    Enum.each(snapshot["events"] || [], &(IO.puts(JSON.encode!(&1))))
    IO.puts("JARVIS_TRACE_END")
    :ok
  rescue
    _ -> IO.puts("JARVIS_TRACE_UNAVAILABLE")
  end
end
