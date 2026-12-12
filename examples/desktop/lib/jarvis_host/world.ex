defmodule NookDesktop.JarvisHost.World do
  @moduledoc "Trusted adapter from consented coarse native frames to Jarvis world cognition."

  @doc "No background route without an armed pin, explicit opt-in and a qualified local model."
  def background_route(routes, model, automatic?, armed?) do
    if automatic? and armed? and is_binary(model) do
      find_route(routes, model)
    end
  end

  @doc "Translate only the coarse state; native revisions and canonical sequence numbers differ."
  def ingest(server, source, nil, 0, project, frame, _previous) do
    with {:ok, generation} <- Jarvis.connect_source(server, source) do
      with {:ok, batch} <-
             Jarvis.Host.Activity.seed(source, generation, frame.state, project, frame.engaged),
           batch <- batch ++ application_batch(source, generation, 3, project, frame),
           :ok <- Jarvis.ingest_batch(server, batch) do
        {:ok, generation, length(batch)}
      else
        error ->
          Jarvis.disconnect_source(server, source, generation)
          error
      end
    end
  end

  def ingest(server, source, generation, seq, project, frame, previous) do
    values =
      if previous && {previous.state, previous.engaged} == {frame.state, frame.engaged} do
        [{:heartbeat, %{}}]
      else
        [
          {:session, %{state: frame.state}},
          {:workspace, %{project_id: project}},
          {:activity, %{engaged: frame.engaged}}
        ]
      end

    batch =
      Enum.with_index(values, seq + 1)
      |> Enum.map(fn {{kind, data}, sequence} ->
        struct!(Jarvis.Observation,
          source_id: source,
          generation: generation,
          sequence: sequence,
          kind: kind,
          data: data
        )
      end)

    app_changed =
      is_nil(previous) or Map.get(previous, :application) != Map.get(frame, :application) or
        {previous.state, previous.engaged} != {frame.state, frame.engaged}

    batch =
      if app_changed,
        do: batch ++ application_batch(source, generation, seq + length(batch), project, frame),
        else: batch

    with :ok <- Jarvis.ingest_batch(server, batch), do: {:ok, generation, seq + length(batch)}
  end

  defp application_batch(source, generation, seq, project, %{
         state: :active,
         engaged: true,
         application: application
       })
       when is_binary(project) do
    [
      struct!(Jarvis.Observation,
        source_id: source,
        generation: generation,
        sequence: seq + 1,
        kind: :application,
        data: %{project_id: project, application: application}
      )
    ]
  end

  defp application_batch(_, _, _, _, _), do: []

  def work_sample(server, source, generation, seq, project, sample) do
    obs =
      struct!(Jarvis.Observation,
        source_id: source,
        generation: generation,
        sequence: seq + 1,
        kind: :work_sample,
        data: %{project_id: project, sample: sample}
      )

    with :ok <- Jarvis.ingest(server, obs), do: {:ok, seq + 1}
  end

  # One admission batch avoids scheduling a duplicate scan interpretation
  # before the corresponding material file evidence is available.
  def checkout_work(server, source, generation, seq, project, facts, samples) do
    values = [
      {:project_status, %{project_id: project, facts: facts}}
      | Enum.map(samples, fn sample ->
          {:work_sample, %{project_id: project, sample: sample}}
        end)
    ]

    batch =
      Enum.with_index(values, seq + 1)
      |> Enum.map(fn {{kind, data}, sequence} ->
        struct!(Jarvis.Observation,
          source_id: source,
          generation: generation,
          sequence: sequence,
          kind: kind,
          data: data
        )
      end)

    with :ok <- Jarvis.ingest_batch(server, batch), do: {:ok, seq + length(batch)}
  end

  @doc "One committed project frame; never reuse a previous view on pause, error or scope loss."
  def frame(server, project) when is_binary(project) do
    case Jarvis.host_frame(server, project) do
      {:ok,
       %{
         "disposition" => "replace",
         "storage_ok" => true,
         "mode" => "running",
         "view" => %{"project_id" => ^project} = view
       }} ->
        {:ok, view}

      {:ok, %{"disposition" => "clear", "reason" => reason}} ->
        {:error, reason}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_frame}
    end
  catch
    :exit, _ -> {:error, :runtime_unavailable}
  end

  def frame(_, _), do: {:error, :no_project}

  @doc "Keep accepted commentary distinct from facts and preserve original citation IDs."
  def latest(view) do
    rows =
      Map.get(view, "interpretations", [])
      |> Enum.reject(fn row ->
        context = row["context"] || %{}

        case context["evidence"] do
          [%{"data" => %{"source_id" => "checkout"}} | _] ->
            context["purpose"] == "interpret_work" and
              not Jarvis.Core.WorldModel.Knowledge.checkout_context_related?(context)

          _ ->
            false
        end
      end)

    work = Enum.filter(rows, &(get_in(&1, ["context", "purpose"]) == "interpret_work"))
    chosen = if work == [], do: rows, else: work
    %{latest: List.first(chosen), accepted: Enum.find(chosen, &(&1["status"] == "accepted"))}
  end

  defp find_route(routes, model) do
    Enum.find_value(routes, fn route ->
      if route["model"] == model and route["mode"] == "local" and route["structured"] == true,
        do: route["id"]
    end)
  end
end
