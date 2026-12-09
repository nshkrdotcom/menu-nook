defmodule NookDesktop.JarvisHost.World do
  @moduledoc "Trusted adapter from consented coarse native frames to Jarvis world cognition."
  @compile {:no_warn_undefined, [Jarvis, Jarvis.Host.Activity]}

  @doc "No background route without an armed pin, explicit opt-in and a qualified local model."
  def background_route(routes, model, automatic?, armed?) do
    if automatic? and armed? and is_binary(model) do
      Enum.find_value(routes, fn route ->
        if route["model"] == model and route["mode"] == "local" and route["structured"] == true,
          do: route["id"]
      end)
    end
  end

  @doc "Translate only the coarse state; native revisions and canonical sequence numbers differ."
  def ingest(server, source, nil, 0, project, frame, _previous) do
    with {:ok, generation} <- Jarvis.connect_source(server, source) do
      with {:ok, batch} <- Jarvis.Host.Activity.seed(source, generation, frame.state, project, frame.engaged),
           :ok <- Jarvis.ingest_batch(server, batch) do
        {:ok, generation, 3}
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
        [{:session, %{state: frame.state}}, {:workspace, %{project_id: project}},
         {:activity, %{engaged: frame.engaged}}]
      end

    batch = Enum.with_index(values, seq + 1) |> Enum.map(fn {{kind, data}, sequence} ->
      struct!(Jarvis.Observation, source_id: source, generation: generation,
        sequence: sequence, kind: kind, data: data)
    end)

    with :ok <- Jarvis.ingest_batch(server, batch), do: {:ok, generation, seq + length(batch)}
  end

  @doc "One committed project frame; never reuse a previous view on pause, error or scope loss."
  def frame(server, project) when is_binary(project) do
    case Jarvis.host_frame(server, project) do
      {:ok, %{"disposition" => "replace", "storage_ok" => true, "mode" => "running",
             "view" => %{"project_id" => ^project} = view}} -> {:ok, view}
      {:ok, %{"disposition" => "clear", "reason" => reason}} -> {:error, reason}
      {:error, _} = error -> error
      _ -> {:error, :invalid_frame}
    end
  catch
    :exit, _ -> {:error, :runtime_unavailable}
  end
  def frame(_, _), do: {:error, :no_project}

  @doc "Keep accepted commentary distinct from facts and preserve original citation IDs."
  def latest(view) do
    rows = Map.get(view, "interpretations", [])
    %{latest: List.first(rows), accepted: Enum.find(rows, &(&1["status"] == "accepted"))}
  end
end
