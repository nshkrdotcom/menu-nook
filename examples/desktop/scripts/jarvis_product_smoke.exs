# Real local structured inference, native Git acquisition, actual host
# supervision and SQLite. No synthetic activity, pin, or manual inference.
defmodule NookJarvisProductSmoke do
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis

  def run do
    for app <- [:jarvis, :exqlite, :ollixir], do: {:ok, _} = Application.ensure_all_started(app)
    [{H.Supervisor, config}] = H.children()
    [model] = config.qualified_models
    fixture = System.fetch_env!("NOOK_JARVIS_SMOKE_CHECKOUT")
    resource = Path.join(fixture, "retry_policy.ex")
    {:ok, registry} = H.Registry.start_link(config)
    {:ok, project, :new} = H.Registry.enroll(fixture)
    :ok = H.Registry.preferences(%{pin: nil, model: model, auto_review: false})
    :ok = H.Registry.checkout_grant(project, true)
    GenServer.stop(registry)

    {:ok, supervisor} = H.Supervisor.start_link(config)
    try do
      first = await_record(project, "git_commit", "3")
      IO.puts("PASS: independent committed-work interpretation (#{model})")
      print_summary(first)
      false = Jarvis.snapshot(@server).sources["desktop"].connected?
      %{pin: nil, auto_review: false} = H.Registry.preferences()
      {:ok, head} = Jarvis.checkout_frontier(@server, project)
      true = is_binary(head)

      write(resource, 5)
      second = await_record(project, "git_diff", "5", "3")
      print_summary(second)
      true = length(second["result"]["summary"]["evidence_ids"]) >= 2
      write(resource, 7)
      third = await_record(project, "git_diff", "7", "5")
      true = third["id"] != second["id"]
      true = length(third["result"]["summary"]["evidence_ids"]) >= 2
      print_summary(third)
      IO.puts("PASS: successive same-count edits and cited prior context")
      git!(config.git, fixture, ["add", "retry_policy.ex"])
      git!(config.git, fixture, ["-c", "user.name=Jarvis Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "Increase retry limit"])
      final = await_record(project, "git_commit", "7", "3")
      print_summary(final)
      {:ok, new_head} = Jarvis.checkout_frontier(@server, project)
      true = new_head != head
      false = Jarvis.snapshot(@server).sources["desktop"].connected?
      IO.puts("PASS: clean checkout advances durable history frontier")
    after
      Supervisor.stop(supervisor)
    end

    {:ok, supervisor} = H.Supervisor.start_link(config)
    try do
      before = accepted(project)
      true = length(before) >= 4
      ids = Enum.map(before, & &1["id"]) |> Enum.sort()
      Process.sleep(H.Work.interval_ms() + 2_000)
      ^ids = accepted(project) |> Enum.map(& &1["id"]) |> Enum.sort()
      IO.puts("PASS: SQLite recovery and unchanged-work deduplication")
      :ok = H.Checkout.grant(project, false)
      write(resource, 11)
      Process.sleep(H.Work.interval_ms() + 2_000)
      ^ids = accepted(project) |> Enum.map(& &1["id"]) |> Enum.sort()
      [] = H.Registry.checkout_policy().projects
      IO.puts("PASS: revoked scope admits no new interpretation")
      :ok = H.Checkout.pause()
    after
      Supervisor.stop(supervisor)
    end
    {:ok, supervisor} = H.Supervisor.start_link(config)
    try do
      %{paused: true, projects: []} = H.Registry.checkout_policy()
      :paused = Jarvis.snapshot(@server).mode
      IO.puts("PASS: persistent global pause and denial")
    after
      Supervisor.stop(supervisor)
    end
    for name <- ["jarvis.sqlite3", "projects.sqlite3"] do
      {:ok, conn} = Exqlite.Sqlite3.open(Path.join(config.dir, name))
      {:ok, statement} = Exqlite.Sqlite3.prepare(conn, "PRAGMA quick_check")
      {:row, ["ok"]} = Exqlite.Sqlite3.step(conn, statement)
      :ok = Exqlite.Sqlite3.release(conn, statement)
      :ok = Exqlite.Sqlite3.close(conn)
    end
    IO.puts("PASS: SQLite quick_check")
    IO.puts("JARVIS_INDEPENDENT_PRODUCT_FIXTURE_PASSED")
  end

  defp write(resource, value) do
    File.write!(resource, "defmodule RetryPolicy do\n  def retry_limit, do: #{value}\nend\n")
  end

  defp git!(git, dir, args) do
    {_, 0} = System.cmd(git, ["-C", dir] ++ args, stderr_to_stdout: true)
    :ok
  end

  defp accepted(project) do
    {:ok, view} = Jarvis.world_model(@server, project)
    Enum.filter(view["interpretations"], &(&1["status"] == "accepted" and &1["context"]["purpose"] == "interpret_work"))
  end

  defp await_record(project, representation, value, previous \\ nil) do
    await_record(project, representation, value, previous, System.monotonic_time(:millisecond) + 180_000)
  end

  defp await_record(project, representation, value, previous, deadline) do
    match = Enum.find(accepted(project), fn row ->
      data = get_in(row, ["context", "evidence", Access.at(0), "data"])
      data["representation"] == representation and String.contains?(data["text"], "do: " <> value)
    end)
    if match do
      summary = String.downcase(match["result"]["summary"]["text"])
      # Require actual numeric values, not a digit inside a hash or citation.
      # A later observation must also describe the earlier observed value.
      values = Regex.scan(~r/\b[0-9]+\b/, summary) |> List.flatten()
      unless String.contains?(summary, "retry") and value in values and
          (is_nil(previous) or previous in values) do
        raise "Semantic acceptance failed (expected retry limit #{value}, " <>
          "prior #{previous || "not applicable"}): #{summary}"
      end
      match
    else
      if System.monotonic_time(:millisecond) >= deadline do
        raise "Expected #{representation} for retry limit #{value} not accepted; checkout: #{inspect(H.Checkout.status().results)}; cognition: #{inspect(Jarvis.world_status(@server))}"
      end
      Process.sleep(500)
      await_record(project, representation, value, previous, deadline)
    end
  end

  defp print_summary(record), do: IO.puts("  " <> record["result"]["summary"]["text"])
end
NookJarvisProductSmoke.run()
