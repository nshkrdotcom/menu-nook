defmodule NookDesktop.JarvisHost.Trace do
  @moduledoc "Safe operational trace adapter. Optional Jarvis dependency; never inspect private state."
  alias NookDesktop.JarvisHost, as: H

  def id, do: H.id()

  def emit(event, fields \\ %{}) do
    if Code.ensure_loaded?(Jarvis.Diagnostics), do: Jarvis.Diagnostics.emit(event, fields)
    :ok
  end

  def exception(event, error, stack, fields) do
    if Code.ensure_loaded?(Jarvis.Diagnostics),
      do: Jarvis.Diagnostics.exception(event, error, stack, fields)

    :ok
  end

  def with_context(fields, fun) do
    if Code.ensure_loaded?(Jarvis.Diagnostics),
      do: Jarvis.Diagnostics.with_context(fields, fun),
      else: fun.()
  end

  def outcome(:ok), do: %{status: :ok}
  def outcome({:ok, _}), do: %{status: :ok}
  def outcome({:error, reason}), do: %{status: :error, reason: reason}
  def outcome(_), do: %{status: :unexpected_result}

  def snapshot(limit \\ 256) do
    if Code.ensure_loaded?(Jarvis.Diagnostics) do
      processes =
        for {label, name} <- [
              {"runtime", NookDesktop.Jarvis},
              {"checkout", H.Checkout},
              {"registry", H.Registry},
              {"activity", H.Activity},
              {"session", H.Session},
              {"trace", Jarvis.Diagnostics}
            ],
            into: %{},
            do: {label, Jarvis.Diagnostics.process_health(name)}

      Jarvis.Diagnostics.snapshot(limit) |> Map.put("processes", processes)
    else
      %{"available" => false, "reason" => "jarvis_dependency_unavailable"}
    end
  end

  @doc false
  def print_selection(rows) do
    filtered =
      Enum.reject(rows, &(&1["event"] in ~w(git_command store_save) and &1["status"] == "ok"))

    important =
      Enum.filter(filtered, fn row ->
        row["event"] in ~w(runtime_start_phase runtime_start_failed runtime_started interpretation_queued
        interpretation_started interpretation_admission interpretation_finished inference_finished
        citation_validation worker_exception worker_failed store_failure store_history report_failed) or
          row["status"] in ~w(error failed cancelled interrupted denied timeout off_current_chain)
      end)

    selected =
      (Enum.take(important, -128) ++ Enum.take(filtered, -32))
      |> Enum.uniq_by(& &1["seq"])
      |> Enum.sort_by(& &1["seq"])

    important_ids = MapSet.new(important, & &1["seq"])

    {selected,
     %{
       "omitted_by_print_filter" => length(rows) - length(filtered),
       "omitted_by_print_limit" => length(filtered) - length(selected),
       "important_events" => length(important),
       "printed_important_events" =>
         Enum.count(selected, &MapSet.member?(important_ids, &1["seq"]))
     }}
  end

  # Disposable fixture failures are printed before their supervisor stops.
  # Nothing here reads SQLite, raw model responses or work-sample text.
  def print do
    snapshot = snapshot(1024)
    rows = snapshot["events"] || []
    {selected, counts} = print_selection(rows)
    header = snapshot |> Map.delete("events") |> Map.merge(counts)
    IO.puts("JARVIS_TRACE_BEGIN")
    IO.puts(JSON.encode!(header))
    Enum.each(selected, &IO.puts(JSON.encode!(&1)))
    IO.puts("JARVIS_TRACE_END")
    :ok
  rescue
    _ -> IO.puts("JARVIS_TRACE_UNAVAILABLE")
  end
end
