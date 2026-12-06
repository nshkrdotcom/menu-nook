defmodule NookDesktop.JarvisHost.Registry do
  @moduledoc "Private profile-only opaque ID to checkout mapping; never used as prompt context."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  alias Exqlite.Sqlite3, as: SQL
  @compile {:no_warn_undefined, [Exqlite.Sqlite3, Jarvis]}

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def ids, do: GenServer.call(__MODULE__, :ids)
  def startup_ids, do: GenServer.call(__MODULE__, :startup_ids)
  def pending_forgets, do: GenServer.call(__MODULE__, :pending_forgets)
  def mark_forget(id), do: GenServer.call(__MODULE__, {:mark_forget, id})
  def projects, do: GenServer.call(__MODULE__, :projects)
  def enroll(path), do: GenServer.call(__MODULE__, {:enroll, path}, 30_000)
  def remove(id), do: GenServer.call(__MODULE__, {:remove, id})

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    with {:ok, db} <- SQL.open(Path.join(config.dir, "projects.sqlite3")),
         :ok <- SQL.execute(db, "PRAGMA busy_timeout=100; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA secure_delete=ON; CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, forgetting INTEGER NOT NULL DEFAULT 0 CHECK(forgetting IN (0,1)));"),
         {:ok, stmt} <- SQL.prepare(db, "SELECT id,path,forgetting FROM projects LIMIT 257") do
      result = load(db, stmt, %{})
      SQL.release(db, stmt)
      case result do
        {:ok, projects} when map_size(projects) <= 256 -> {:ok, %{db: db, projects: projects, config: config}}
        _ -> SQL.close(db); {:stop, :invalid_registry}
      end
    else
      _ -> {:stop, :registry_unavailable}
    end
  end

  defp load(db, stmt, acc) do
    case SQL.step(db, stmt) do
      {:row, [id, path, forgetting]} when is_binary(id) and is_binary(path) and forgetting in [0, 1] ->
        if H.Wire.id?(id), do: load(db, stmt, Map.put(acc, id, %{path: path, forgetting: forgetting == 1})), else: {:error, :invalid_registry}
      :done -> {:ok, acc}
      _ -> {:error, :invalid_registry}
    end
  end

  @impl true
  def handle_call(:ids, _, s), do: {:reply, Map.keys(active(s)), s}
  def handle_call(:startup_ids, _, s), do: {:reply, Map.keys(s.projects), s}
  def handle_call(:pending_forgets, _, s), do: {:reply, for({id, %{forgetting: true}} <- s.projects, do: id), s}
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
        {_, %{forgetting: true}} -> {:reply, {:error, :forget_pending}, s}
        {id, _} -> {:reply, {:ok, id, :existing}, s}
        nil ->
          id = H.id()
          case write(s.db, "INSERT INTO projects(id,path) VALUES (?,?)", [id, path]) do
            :ok -> {:reply, {:ok, id, :new}, %{s | projects: Map.put(s.projects, id, %{path: path, forgetting: false})}}
            error -> {:reply, error, s}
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

  defp active(s), do: Map.new(for {id, %{path: path, forgetting: false}} <- s.projects, do: {id, path})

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
