defmodule NookDesktop.JarvisHost.Registry do
  @moduledoc "Private profile-only opaque ID to checkout mapping; never used as prompt context."
  use GenServer
  require Logger
  alias NookDesktop.JarvisHost, as: H
  alias Exqlite.Sqlite3, as: SQL

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def ids, do: GenServer.call(__MODULE__, :ids)
  def startup_ids, do: GenServer.call(__MODULE__, :startup_ids)
  def pending_forgets, do: GenServer.call(__MODULE__, :pending_forgets)
  def mark_forget(id), do: GenServer.call(__MODULE__, {:mark_forget, id})
  def projects, do: GenServer.call(__MODULE__, :projects)
  def enroll(path), do: GenServer.call(__MODULE__, {:enroll, path}, 30_000)
  def preferences, do: GenServer.call(__MODULE__, :preferences)
  def preferences(value), do: GenServer.call(__MODULE__, {:preferences, value})
  def work_permission(id), do: GenServer.call(__MODULE__, {:work_permission, id})

  def work_permission(id, allowed),
    do: GenServer.call(__MODULE__, {:work_permission, id, allowed})

  def remove(id), do: GenServer.call(__MODULE__, {:remove, id})
  def checkout_policy, do: GenServer.call(__MODULE__, :checkout_policy)
  def checkout_grant(id, allowed), do: GenServer.call(__MODULE__, {:checkout_grant, id, allowed})
  def checkout_pause(paused), do: GenServer.call(__MODULE__, {:checkout_pause, paused})

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    # Supervisor shutdown must run terminate/2 before the profile is reused.
    Process.flag(:trap_exit, true)

    with {:ok, db} <- startup_step(:open, SQL.open(Path.join(config.dir, "projects.sqlite3"))),
         :ok <-
           startup_step(
             :schema,
             SQL.execute(
               db,
               "PRAGMA busy_timeout=100; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA secure_delete=ON; PRAGMA foreign_keys=ON; CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, forgetting INTEGER NOT NULL DEFAULT 0 CHECK(forgetting IN (0,1))); CREATE TABLE IF NOT EXISTS desktop_preferences(id INTEGER PRIMARY KEY CHECK(id=1), payload TEXT NOT NULL); CREATE TABLE IF NOT EXISTS work_permissions(project_id TEXT PRIMARY KEY REFERENCES projects(id) ON DELETE CASCADE, allowed INTEGER NOT NULL CHECK(allowed IN (0,1))); CREATE TABLE IF NOT EXISTS checkout_grants(project_id TEXT PRIMARY KEY REFERENCES projects(id) ON DELETE CASCADE, allowed INTEGER NOT NULL CHECK(allowed IN (0,1))); CREATE TABLE IF NOT EXISTS checkout_control(id INTEGER PRIMARY KEY CHECK(id=1), paused INTEGER NOT NULL CHECK(paused IN (0,1)));"
             )
           ),
         {:ok, stmt} <-
           startup_step(
             :load_prepare,
             SQL.prepare(db, "SELECT id,path,forgetting FROM projects LIMIT 257")
           ) do
      result = load(db, stmt, %{})
      SQL.release(db, stmt)

      case result do
        {:ok, projects} when map_size(projects) <= 256 ->
          s = %{db: db, projects: projects, config: config}

          H.Trace.emit(:runtime_started, %{
            component: :registry,
            project_count: map_size(projects)
          })

          {:ok, Map.put(s, :preferences, load_preferences(s))}

        _ ->
          H.Trace.emit(:runtime_start_failed, %{
            component: :registry,
            stage: :load,
            reason: :invalid_registry
          })

          SQL.close(db)
          {:stop, :invalid_registry}
      end
    else
      _ -> {:stop, :registry_unavailable}
    end
  end

  defp startup_step(stage, {:error, reason} = error) do
    H.Trace.emit(:runtime_start_failed, %{component: :registry, stage: stage, reason: reason})
    error
  end

  defp startup_step(_, result), do: result

  defp load(db, stmt, acc) do
    case SQL.step(db, stmt) do
      {:row, [id, path, forgetting]}
      when is_binary(id) and is_binary(path) and forgetting in [0, 1] ->
        if H.Wire.id?(id),
          do: load(db, stmt, Map.put(acc, id, %{path: path, forgetting: forgetting == 1})),
          else: {:error, :invalid_registry}

      :done ->
        {:ok, acc}

      _ ->
        {:error, :invalid_registry}
    end
  end

  defp models(s) do
    Map.get_lazy(s.config, :models, fn ->
      {:ok, names} = NookDesktop.JarvisConfig.models(s.config.model)
      names
    end)
  end

  defp load_preferences(s) do
    default = %{
      pin: nil,
      model: List.first(models(s)),
      auto_review: Map.get(s.config, :auto_review, false)
    }

    with {:ok, stmt} <- SQL.prepare(s.db, "SELECT payload FROM desktop_preferences WHERE id=1") do
      try do
        case SQL.step(s.db, stmt) do
          {:row, [raw]} when is_binary(raw) and byte_size(raw) <= 1024 ->
            case JSON.decode(raw) do
              {:ok, %{"pin" => pin, "model" => model, "auto_review" => auto} = data}
              when map_size(data) == 3 and is_boolean(auto) ->
                %{
                  pin: if(Map.has_key?(active(s), pin), do: pin, else: nil),
                  model: if(model in models(s), do: model, else: nil),
                  auto_review: auto
                }

              _ ->
                %{default | auto_review: false, model: nil}
            end

          :done ->
            default

          _ ->
            %{default | auto_review: false, model: nil}
        end
      after
        SQL.release(s.db, stmt)
      end
    else
      _ -> %{default | auto_review: false, model: nil}
    end
  end

  @impl true
  def handle_call(:preferences, _, s), do: {:reply, s.preferences, s}

  def handle_call({:preferences, %{pin: pin, model: model, auto_review: auto} = value}, _, s) do
    if map_size(value) == 3 and (is_nil(pin) or Map.has_key?(active(s), pin)) and
         (is_nil(model) or model in models(s)) and is_boolean(auto) do
      case write(
             s.db,
             "INSERT INTO desktop_preferences(id,payload) VALUES (1,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload",
             [JSON.encode!(value)]
           ) do
        :ok -> {:reply, :ok, %{s | preferences: value}}
        error -> {:reply, error, s}
      end
    else
      {:reply, {:error, :invalid_preferences}, s}
    end
  end

  def handle_call({:work_permission, id}, _, s) do
    value =
      if Map.has_key?(active(s), id) do
        with {:ok, stmt} <-
               SQL.prepare(s.db, "SELECT allowed FROM work_permissions WHERE project_id=?") do
          try do
            with :ok <- SQL.bind(stmt, [id]) do
              case SQL.step(s.db, stmt) do
                {:row, [1]} -> :allowed
                {:row, [0]} -> :denied
                :done -> :unset
                _ -> :denied
              end
            else
              _ -> :denied
            end
          after
            SQL.release(s.db, stmt)
          end
        else
          _ -> :denied
        end
      else
        :denied
      end

    {:reply, value, s}
  end

  def handle_call({:work_permission, id, allowed}, _, s) when is_boolean(allowed) do
    if Map.has_key?(active(s), id) do
      result =
        write(
          s.db,
          "INSERT INTO work_permissions(project_id,allowed) VALUES (?,?) ON CONFLICT(project_id) DO UPDATE SET allowed=excluded.allowed",
          [id, if(allowed, do: 1, else: 0)]
        )

      {:reply, result, s}
    else
      {:reply, {:error, :unknown_project}, s}
    end
  end

  def handle_call(:checkout_policy, _, s) do
    {:reply, checkout_policy(s), s}
  end

  def handle_call({:checkout_permission, id}, _, s) do
    policy = checkout_policy(s)
    {:reply, if(not policy.paused and id in policy.projects, do: :allowed, else: :denied), s}
  end

  def handle_call({:checkout_grant, id, allowed}, {caller, _}, s) when is_boolean(allowed) do
    if policy_owner?(caller) and Map.has_key?(active(s), id) do
      result =
        write(
          s.db,
          "INSERT INTO checkout_grants(project_id,allowed) VALUES (?,?) ON CONFLICT(project_id) DO UPDATE SET allowed=excluded.allowed",
          [id, if(allowed, do: 1, else: 0)]
        )

      {:reply, result, s}
    else
      {:reply, {:error, :checkout_grant_denied}, s}
    end
  end

  def handle_call({:checkout_pause, paused}, {caller, _}, s) when is_boolean(paused) do
    if policy_owner?(caller) do
      result =
        write(
          s.db,
          "INSERT INTO checkout_control(id,paused) VALUES (1,?) ON CONFLICT(id) DO UPDATE SET paused=excluded.paused",
          [if(paused, do: 1, else: 0)]
        )

      {:reply, result, s}
    else
      {:reply, {:error, :checkout_control_denied}, s}
    end
  end

  def handle_call(:ids, _, s), do: {:reply, Map.keys(active(s)), s}
  def handle_call(:startup_ids, _, s), do: {:reply, Map.keys(s.projects), s}

  def handle_call(:pending_forgets, _, s),
    do: {:reply, for({id, %{forgetting: true}} <- s.projects, do: id), s}

  def handle_call(:projects, _, s), do: {:reply, active(s), s}

  def handle_call({:lookup, id}, _, s) do
    case Map.fetch(s.projects, id) do
      {:ok, %{path: path, forgetting: false}} -> {:reply, {:ok, path, s.config}, s}
      _ -> {:reply, {:error, :unknown_project}, s}
    end
  end

  def handle_call({:enroll, path}, _, s) do
    with {:ok, path} <- H.Scanner.validate(path, s.config),
         true <- map_size(s.projects) < 256 do
      case Enum.find(s.projects, fn {_, existing} -> existing.path == path end) do
        {_, %{forgetting: true}} ->
          {:reply, {:error, :forget_pending}, s}

        {id, _} ->
          {:reply, {:ok, id, :existing}, s}

        nil ->
          id = H.id()

          case write(s.db, "INSERT INTO projects(id,path) VALUES (?,?)", [id, path]) do
            :ok ->
              {:reply, {:ok, id, :new},
               %{s | projects: Map.put(s.projects, id, %{path: path, forgetting: false})}}

            error ->
              {:reply, error, s}
          end
      end
    else
      _ -> {:reply, {:error, :invalid_checkout_or_limit}, s}
    end
  end

  def handle_call({:mark_forget, id}, _, s) do
    if Map.has_key?(s.projects, id) do
      case write(s.db, "UPDATE projects SET forgetting=1 WHERE id=?", [id]) do
        :ok -> {:reply, :ok, put_in(s, [:projects, id, :forgetting], true)}
        error -> {:reply, error, s}
      end
    else
      {:reply, {:error, :unknown_project}, s}
    end
  end

  def handle_call({:remove, id}, _, s) do
    case write(s.db, "DELETE FROM projects WHERE id=?", [id]) do
      :ok -> {:reply, :ok, %{s | projects: Map.delete(s.projects, id)}}
      error -> {:reply, error, s}
    end
  end

  # Scanner.validate/2 invokes bounded native helpers synchronously. The
  # Process wrapper collects their exit status; with shutdown exits trapped,
  # the registry can also receive the linked port's normal exit notification.
  @impl true
  def handle_info({:EXIT, port, :normal}, s) when is_port(port), do: {:noreply, s}

  def handle_info(_message, s) do
    # Keep unexpected messages observable without logging private payloads.
    Logger.error("Jarvis registry received unexpected message in handle_info/2")
    {:noreply, s}
  end

  defp policy_owner?(caller) do
    case Process.whereis(H.Checkout) do
      nil -> true
      ^caller -> true
      _ -> false
    end
  end

  defp checkout_policy(s) do
    with {:ok, paused} <- read_rows(s.db, "SELECT paused FROM checkout_control WHERE id=1"),
         {:ok, rows} <-
           read_rows(s.db, "SELECT project_id FROM checkout_grants WHERE allowed=1 LIMIT 257"),
         true <- paused in [[], [[0]], [[1]]] and length(rows) <= 256 do
      projects = for [id] <- rows, Map.has_key?(active(s), id), do: id
      %{paused: paused == [[1]], projects: Enum.sort(projects)}
    else
      _ -> %{paused: true, projects: []}
    end
  end

  defp read_rows(db, sql) do
    with {:ok, stmt} <- SQL.prepare(db, sql) do
      try do
        collect_rows(db, stmt, [])
      after
        SQL.release(db, stmt)
      end
    end
  end

  defp collect_rows(db, stmt, rows) do
    case SQL.step(db, stmt) do
      {:row, row} -> collect_rows(db, stmt, [row | rows])
      :done -> {:ok, rows}
      _ -> {:error, :registry_read_failed}
    end
  end

  defp active(s),
    do: Map.new(for {id, %{path: path, forgetting: false}} <- s.projects, do: {id, path})

  defp write(db, sql, args) do
    with {:ok, stmt} <- SQL.prepare(db, sql) do
      try do
        with :ok <- SQL.bind(stmt, args), :done <- SQL.step(db, stmt), do: :ok
      after
        SQL.release(db, stmt)
      end
    end
  end

  @impl true
  def terminate(_, s), do: SQL.close(s.db)
end
