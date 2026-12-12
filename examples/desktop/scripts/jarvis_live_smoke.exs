# Run only from the Windows qualification script. Synthetic states, real
# installed local Ollama route, real native Git helper, and private SQLite.
defmodule NookJarvisLiveSmoke do
  alias NookDesktop.JarvisHost, as: H
  alias H.{Card, World}
  alias Jarvis.Core.WorldModel.Query

  def run do
    for app <- [:jarvis, :exqlite, :ollixir], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, config} = H.configuration()
    if Map.get(config, :journal_format) == 1, do: raise("Historical checkout fixture is not a current-format qualification or administration entry point")
    [model] = config.qualified_models
    fixture = System.fetch_env!("NOOK_JARVIS_SMOKE_CHECKOUT")
    {:ok, registry} = H.Registry.start_link(config)
    {:ok, project, :new} = H.Registry.enroll(fixture)
    prefs = %{pin: project, model: model, auto_review: true}
    :ok = H.Registry.preferences(prefs)
    {:ok, server} = legacy_runtime(config)
    %{durable?: true, storage_ok?: true, routes: routes} = Jarvis.snapshot(server)
    route = World.background_route(routes, model, true, true)
    true = is_binary(route)
    :ok = Jarvis.configure_background(server, route)
    IO.puts("PASS: native checkout admission, registry and SQLite runtime")

    active = %{state: :active, engaged: true}
    idle = %{state: :idle, engaged: false}
    {:ok, generation, 3} = World.ingest(server, "desktop", nil, 0, project, active, nil)
    Process.sleep(1_300)
    {:ok, ^generation, 6} = World.ingest(server, "desktop", generation, 3, project, idle, active)
    {record, view, seq} = await(server, project, generation, idle, 6, System.monotonic_time(:millisecond) + 75_000)
    "interpret_episode" = record["context"]["purpose"]
    [source] = record["context"]["evidence"]
    "activity_episode" = source["kind"]
    refs = record["result"]["summary"]["evidence_ids"]
    {:ok, [_ | _]} = Query.resolve(view, refs)
    card = Card.snapshot(project, "Synthetic fixture", %{}, true, view)
    "ready" = card.state
    nil = card.review_revision
    true = String.contains?(card.text, hd(refs))
    IO.puts("PASS: actual local structured interpretation and native card projection (#{model})")

    # Prove pause clears the frame, not the durable accepted observation.
    :ok = Jarvis.configure_background(server, nil)
    :ok = Jarvis.disconnect_source(server, "desktop", generation)
    :ok = Jarvis.pause(server)
    {:error, "paused"} = World.frame(server, project)
    "" = Card.snapshot(project, "Synthetic fixture", %{}, false, view).text
    true = seq >= 6
    GenServer.stop(server)
    GenServer.stop(registry)

    {:ok, registry} = H.Registry.start_link(config)
    [^project] = H.Registry.ids()
    ^prefs = H.Registry.preferences()
    {:ok, server} = legacy_runtime(config)
    %{durable?: true, storage_ok?: true} = Jarvis.snapshot(server)
    %{"background_route" => nil} = Jarvis.world_status(server)
    {:ok, recovered} = World.frame(server, project)
    id = record["id"]
    true = Enum.any?(recovered["interpretations"], &(&1["id"] == id and &1["status"] == "accepted"))
    {:ok, [_ | _]} = Query.resolve(recovered, refs)
    GenServer.stop(server)
    GenServer.stop(registry)
    for name <- ["jarvis.sqlite3", "projects.sqlite3"] do
      {:ok, conn} = Exqlite.Sqlite3.open(Path.join(config.dir, name))
      {:ok, statement} = Exqlite.Sqlite3.prepare(conn, "PRAGMA quick_check")
      {:row, ["ok"]} = Exqlite.Sqlite3.step(conn, statement)
      :done = Exqlite.Sqlite3.step(conn, statement)
      :ok = Exqlite.Sqlite3.release(conn, statement)
      :ok = Exqlite.Sqlite3.close(conn)
      IO.puts("PASS: #{name} quick_check and restart")
    end
    IO.puts("NOOK_JARVIS_WINDOWS_LOCAL_LOOP_VERIFIED")
  end

  defp legacy_runtime(config) do
    Jarvis.start_link(name: NookDesktop.Jarvis, profile: "desktop", sources: ["desktop"],
      projects: H.Registry.startup_ids(), store: {Jarvis.Store.SQLite, config.path},
      executor: {H.Scanner, H.Registry}, routes: H.routes(config), source_ttl_ms: 15_000)
  end

  defp await(server, project, generation, idle, seq, deadline) do
    {:ok, view} = World.frame(server, project)
    case Enum.find(view["interpretations"], &(&1["context"]["purpose"] == "interpret_episode")) do
      %{"status" => "accepted"} = row -> {row, view, seq}
      %{"status" => status} = row when status != "running" ->
        raise "Local interpretation #{status}: #{row["reason"]}"
      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise "Local interpretation deadline: #{inspect(Jarvis.world_status(server))}"
        end
        Process.sleep(500)
        {:ok, ^generation, next} = World.ingest(server, "desktop", generation, seq, project, idle, idle)
        await(server, project, generation, idle, next, deadline)
    end
  end
end

NookJarvisLiveSmoke.run()
