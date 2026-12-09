# Report only retained execution status from a previous disposable product fixture.
alias Exqlite.Sqlite3, as: SQL
alias NookDesktop.JarvisHost, as: H

try do
  root = System.fetch_env!("NOOK_JARVIS_PREVIOUS_FIXTURE")
  dir = Path.join(root, "profile")
  db = Path.join(dir, "jarvis.sqlite3")
  helper = System.fetch_env!("NOOK_JARVIS_NATIVE")
  true = File.regular?(db)
  {:ok, "OK"} = H.Process.run(helper, ["--jarvis-profile-check", dir])
  {:ok, _} = Application.ensure_all_started(:jarvis)
  {:ok, _} = Application.ensure_all_started(:exqlite)
  {:ok, conn} = SQL.open(db)

  try do
    :ok = SQL.execute(conn, "PRAGMA query_only=ON")
    {:ok, ledger} = Jarvis.Store.SQLite.load(conn)
    attempts = ledger["world_knowledge"] |> Map.values() |> Enum.map(fn row ->
      Map.take(row, ~w(status reason attempts))
    end)
    IO.puts("Previous disposable fixture attempts: #{inspect(attempts)}")
  after
    :ok = SQL.close(conn)
  end
rescue
  _ -> IO.puts("Previous disposable fixture status unavailable; proceeding with new fixture.")
end
