# Real local structured inference, native Git acquisition, actual host
# supervision and SQLite. No synthetic activity, pin, or manual inference.
defmodule NookJarvisProductSmoke do
  alias NookDesktop.JarvisHost, as: H
  @server NookDesktop.Jarvis

  def run do
    for app <- [:jarvis, :exqlite, :ollixir], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, config} = H.configuration()

    if Map.get(config, :journal_format) == 1,
      do:
        raise(
          "Historical checkout fixture is not a current-format qualification or administration entry point"
        )

    [model] = config.qualified_models
    fixture = System.fetch_env!("NOOK_JARVIS_SMOKE_CHECKOUT")
    resource = Path.join(fixture, "retry_policy.ex")
    {:ok, registry} = H.Registry.start_link(Map.put(config, :checkout_owner, self()))
    {:ok, project, :new} = H.Registry.enroll(fixture)
    :ok = H.Registry.preferences(%{pin: nil, model: model, auto_review: false})
    :ok = H.Registry.checkout_grant(project, true)
    GenServer.stop(registry)

    # An unrelated intervening commit is real work, but not evidence of
    # the retry policy's value. It must not inherit the retry summary.
    File.write!(
      Path.join(fixture, "cache_policy.ex"),
      "defmodule CachePolicy do\n  def cache_lifetime, do: 90\nend\n"
    )

    git!(config.git, fixture, ["add", "cache_policy.ex"])

    git!(config.git, fixture, [
      "-c",
      "user.name=Jarvis Fixture",
      "-c",
      "user.email=fixture@example.invalid",
      "commit",
      "-qm",
      "Add cache policy"
    ])

    {:ok, supervisor} = H.Supervisor.start_link(config)

    try do
      first = await_record(project, "git_commit", "3")
      IO.puts("PASS: independent committed-work interpretation (#{model})")
      print_summary(first)
      verify_trace(project, first)
      IO.puts("PASS: correlated acquisition, inference and durable trace")
      false = Jarvis.snapshot(@server).sources["desktop"].connected?
      %{pin: nil, auto_review: false} = H.Registry.preferences()
      {:ok, head} = Jarvis.checkout_frontier(@server, project)
      true = is_binary(head)

      unrelated = await_record(project, "git_commit", "90", nil, "cache")
      [_] = unrelated["context"]["evidence"]
      false = String.contains?(String.downcase(unrelated["result"]["summary"]["text"]), "retry")
      print_summary(unrelated)
      IO.puts("PASS: unrelated committed work has its own anchor")

      write(resource, 5)
      second = await_record(project, "git_diff", "5", "3")

      true =
        Enum.all?(second["context"]["evidence"], fn row ->
          not String.contains?(row["data"]["text"], "cache_lifetime")
        end)

      false = String.contains?(String.downcase(second["result"]["summary"]["text"]), "cache")
      IO.puts("PASS: retry edit excludes unrelated cache evidence")
      print_summary(second)
      true = length(second["result"]["summary"]["evidence_ids"]) >= 2
      write(resource, 7)
      third = await_record(project, "git_diff", "7", "5")
      true = third["id"] != second["id"]
      true = length(third["result"]["summary"]["evidence_ids"]) >= 2
      verify_working_comparison(third, "retry", "7", "5")
      verify_trace(project, third)
      print_summary(third)
      IO.puts("PASS: successive same-count edits and cited prior context")
      git!(config.git, fixture, ["add", "retry_policy.ex"])

      git!(config.git, fixture, [
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "Increase retry limit"
      ])

      final = await_record(project, "git_commit", "7", "3")
      print_summary(final)
      {:ok, new_head} = Jarvis.checkout_frontier(@server, project)
      true = new_head != head

      {:ok,
       %{
         "frontier" => ^new_head,
         "coverage" => %{
           "target" => ^new_head,
           "retained_pages" => 1,
           "contiguous_examined" => 1,
           "path_coverage_complete" => true,
           "semantic_pages" => 1,
           "accepted_pages" => 1
         }
       }} = Jarvis.checkout_position(@server, project)

      IO.puts("PASS: exact committed target coverage and accepted anchor projection")
      false = Jarvis.snapshot(@server).sources["desktop"].connected?
      IO.puts("PASS: clean checkout advances durable history frontier")

      # A source test can contain an example model response. Interpret the
      # test and its actual assertion, not the sample summary as a fact.
      File.write!(Path.join(fixture, "queue_fixture_test.exs"), ~S"""
      defmodule QueueFixtureTest do
        use ExUnit.Case
        def queue_depth, do: 17
        test "retains queue depth independently of example commentary" do
          response = %{"summary" => %{"text" => "All invoices are settled.", "evidence_refs" => "e1"}}
          assert queue_depth() == 17
          assert response["summary"]["text"] == "All invoices are settled."
        end
      end
      """)

      git!(config.git, fixture, ["add", "queue_fixture_test.exs"])

      git!(config.git, fixture, [
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "Add queue assertion fixture"
      ])

      example = await_record(project, "git_commit", "17", nil, "queue")
      explanation = String.downcase(example["result"]["summary"]["text"])
      true = String.contains?(explanation, "test")
      true = Enum.any?(["assert", "verif", "check", "expect"], &String.contains?(explanation, &1))
      false = String.starts_with?(explanation, "all invoices are settled")
      print_summary(example)
      IO.puts("PASS: test fixture prose is not adopted as work interpretation")
    rescue
      error ->
        H.Trace.print()
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        H.Trace.print()
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Supervisor.stop(supervisor)
    end

    {:ok, supervisor} = H.Supervisor.start_link(config)

    try do
      before = accepted(project)
      true = length(before) >= 6
      ids = Enum.map(before, & &1["id"]) |> Enum.sort()
      Process.sleep(H.Work.interval_ms() + 2_000)
      ^ids = accepted(project) |> Enum.map(& &1["id"]) |> Enum.sort()
      IO.puts("PASS: SQLite recovery and unchanged-work deduplication")
      {:ok, history} = Jarvis.history(@server, project, 0, 253_402_300_799_999, limit: 32)
      true = history["matched_retained"] >= 6

      true =
        Enum.any?(history["evidence"], fn row ->
          row["kind"] == "work_sample" and
            String.contains?(row["data"]["text"], "def queue_depth, do: 17")
        end)

      verify_indexed_recall(project)

      request = verify_answer()
      # Real bounded follow-up: the middle is missing from initial sampled
      # first/last text. Read the exact committed patch in successive chunks.
      path = Path.join(fixture, "long_policy.ex")

      filler =
        Enum.map_join(1..100, "\n", fn i ->
          "  # ordinary source documentation line #{i}, not a setting"
        end)

      File.write!(
        path,
        "defmodule LongPolicy do\n" <>
          filler <> "\n  def retry_budget, do: 37\n" <> filler <> "\nend\n"
      )

      git!(config.git, fixture, ["add", "long_policy.ex"])

      git!(config.git, fixture, [
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "Add longer policy"
      ])

      fragment = await_fragment(project, System.monotonic_time(:millisecond) + 210_000)
      {:ok, original} = Jarvis.work_evidence(@server, project, fragment["data"]["anchor_id"])
      true = original["data"]["representation"] == "git_commit"
      false = String.contains?(original["data"]["text"], "def retry_budget, do: 37")

      IO.puts(
        "PASS: autonomous typed follow-up recovers omitted middle of exact committed evidence"
      )

      {:ok, threads} = Jarvis.work_threads(@server, project)
      true = Enum.any?(threads["threads"], &(&1["label"] == "long_policy.ex"))
      :ok = H.Checkout.grant(project, false)
      accepted_before_revoke = accepted(project) |> Enum.map(& &1["id"]) |> Enum.sort()
      {:error, _} = Jarvis.work_answer(@server, request, "qualification")
      {:error, _} = Jarvis.work_evidence(@server, project, fragment["id"])
      write(resource, 11)
      Process.sleep(H.Work.interval_ms() + 2_000)
      ^accepted_before_revoke = accepted(project) |> Enum.map(& &1["id"]) |> Enum.sort()
      [] = H.Registry.checkout_policy().projects
      IO.puts("PASS: revoked scope admits no new interpretation")
      :ok = H.Checkout.pause()
    rescue
      error ->
        H.Trace.print()
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        H.Trace.print()
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Supervisor.stop(supervisor)
    end

    {:ok, supervisor} = H.Supervisor.start_link(config)

    try do
      %{paused: true, projects: []} = H.Registry.checkout_policy()
      :paused = Jarvis.snapshot(@server).mode
      IO.puts("PASS: persistent global pause and denial")
    rescue
      error ->
        H.Trace.print()
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        H.Trace.print()
        :erlang.raise(kind, reason, __STACKTRACE__)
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

  defp await_answer(id, deadline) do
    case Jarvis.work_answer(@server, id, "qualification") do
      {:ok, %{"status" => "answered"} = answer} ->
        answer

      {:ok, %{"status" => "pending"}} ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: raise("work answer did not settle")

        Process.sleep(500)
        await_answer(id, deadline)

      other ->
        raise("work answer unavailable: #{inspect(other |> elem(0))}")
    end
  end

  defp await_fragment(project, deadline) do
    {:ok, page} = Jarvis.memory_page(@server, project, term: "retry_budget", limit: 31)

    case Enum.find(
           page["records"],
           &(&1["data"]["representation"] == "git_context" and
               String.contains?(&1["data"]["text"], "def retry_budget, do: 37"))
         ) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: raise("exact follow-up fragment not retained")

        Process.sleep(500)
        await_fragment(project, deadline)

      row ->
        row
    end
  end

  defp verify_working_comparison(record, concept, current, previous) do
    true = Jarvis.Core.WorldModel.Interpretation.working_comparison?(record["context"])
    [anchor, earlier | _] = record["context"]["evidence"]
    true = anchor["record_id"] == earlier["record_id"]

    true =
      Enum.any?(String.split(earlier["data"]["text"], "\n"), fn line ->
        String.starts_with?(line, "+") and String.contains?(line, "do: " <> previous)
      end)

    true = earlier["id"] in record["result"]["summary"]["evidence_ids"]

    text = String.downcase(record["result"]["summary"]["text"])

    case String.split(text, " earlier working observation: ", parts: 2) do
      ["current working observation: " <> latest, prior] ->
        latest_values = Regex.scan(~r/\b[0-9]+\b/, latest) |> List.flatten()
        prior_values = Regex.scan(~r/\b[0-9]+\b/, prior) |> List.flatten()

        unless String.contains?(latest, concept) and String.contains?(prior, concept) and
                 current in latest_values and previous in prior_values and
                 current not in prior_values do
          raise "Working comparison failed (current #{current}; prior #{previous}): #{text}"
        end

      _ ->
        raise "Expected separate current and previous working observation accounts"
    end
  end

  defp verify_trace(project, record) do
    snapshot = H.Trace.snapshot(1024)
    true = snapshot["available"]
    events = snapshot["events"]

    verify_acquisition(events, project)

    verify_interpretation(events, record)
    false = String.contains?(JSON.encode!(snapshot), "def retry_limit")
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

    Enum.filter(
      view["interpretations"],
      &(&1["status"] == "accepted" and &1["context"]["purpose"] == "interpret_work")
    )
  end

  defp await_record(project, representation, value, previous \\ nil, concept \\ "retry") do
    IO.puts("WAIT: #{representation} #{concept} value #{value}; prior #{previous || "none"}")
    now = System.monotonic_time(:millisecond)
    await_record(project, representation, value, previous, concept, now + 210_000, now, nil)
  end

  defp await_record(
         project,
         representation,
         value,
         previous,
         concept,
         deadline,
         last_report,
         last_state
       ) do
    {:ok, view} = Jarvis.world_model(@server, project)

    match =
      find_interpretation(view, representation, value)

    now = System.monotonic_time(:millisecond)

    status =
      if match do
        Map.take(match, ~w(status reason attempts))
      else
        %{
          "status" => "awaiting matching admission",
          "other_attempts" =>
            Enum.map(view["interpretations"], &Map.take(&1, ~w(status reason attempts)))
        }
      end

    last_report =
      if status != last_state or now - last_report >= 10_000 do
        IO.puts("  progress: #{inspect(status)}; remaining #{max(0, div(deadline - now, 1000))}s")
        now
      else
        last_report
      end

    cond do
      not is_nil(match) and match["status"] == "accepted" ->
        summary = String.downcase(match["result"]["summary"]["text"])
        values = Regex.scan(~r/\b[0-9]+\b/, summary) |> List.flatten()
        verify_record(summary, concept, value, values, previous)
        match

      terminal_failure?(match) ->
        raise "Interpretation terminated before acceptance: #{inspect(status)}"

      now >= deadline ->
        raise "Expected #{representation} for #{concept} value #{value} not accepted; attempt: #{inspect(status)}; checkout: #{inspect(H.Checkout.status().results)}; cognition: #{inspect(Jarvis.world_status(@server))}"

      true ->
        Process.sleep(500)

        await_record(
          project,
          representation,
          value,
          previous,
          concept,
          deadline,
          last_report,
          status
        )
    end
  end

  defp print_summary(record), do: IO.puts("  " <> record["result"]["summary"]["text"])

  defp require_model_answer(answer) do
    if answer["basis"] != "local_model_interpretation" do
      raise "Local work answer failed: #{answer["reason"] || "unavailable"}"
    end
  end

  defp verify_comparison(record, events, started) do
    if Jarvis.Core.WorldModel.Interpretation.working_comparison?(record["context"]) do
      true =
        Enum.any?(
          events,
          &(&1["event"] == "citation_validation" and &1["trace"] == started["trace"] and
              &1["comparison_required"] == true and &1["comparison_present"] == true and
              &1["comparison_valid"] == true and &1["comparison_check"] == "ok")
        )
    end
  end

  defp verify_record(summary, concept, value, values, previous) do
    unless String.contains?(summary, concept) and value in values and
             (is_nil(previous) or previous in values) do
      raise "Semantic acceptance failed (expected #{concept} value #{value}, " <>
              "prior #{previous || "not applicable"}): #{summary}"
    end
  end

  defp includes_original?(originals, kind, value) do
    Enum.any?(originals, fn row ->
      row["data"]["representation"] == kind and
        Enum.any?(String.split(row["data"]["text"], "\n"), fn line ->
          String.starts_with?(line, "+") and
            String.contains?(line, "def retry_limit, do: " <> value)
        end)
    end)
  end

  defp find_interpretation(view, representation, value) do
    Enum.find(view["interpretations"], fn row ->
      data = get_in(row, ["context", "evidence", Access.at(0), "data"])

      row["context"]["purpose"] == "interpret_work" and is_map(data) and
        data["representation"] == representation and
        String.contains?(data["text"], "do: " <> value)
    end)
  end

  defp terminal_failure?(match) do
    not is_nil(match) and match["status"] in ~w(failed cancelled interrupted) and
      not Jarvis.Core.WorldModel.Knowledge.checkout_retry_pending?(match)
  end

  defp verify_indexed_recall(project) do
    events = H.Trace.snapshot(1024)["events"]

    true =
      Enum.any?(
        events,
        &(&1["event"] == "store_history" and &1["stage"] == "load" and
            &1["format_version"] == 3 and &1["reference_count"] > 0)
      )

    true =
      Enum.any?(
        events,
        &(&1["event"] == "store_history" and &1["stage"] == "select" and
            &1["project"] == project and &1["status"] == "ok" and &1["selected_count"] > 0)
      )

    IO.puts("PASS: reference-normalized SQLite restart and indexed retained recall")
  end

  defp verify_answer() do
    {:ok, request} =
      Jarvis.ask_work(
        @server,
        "What was the retry limit initially, in the intervening working edit, and after the final commit? Cite the original observation of each of those three events.",
        "qualification"
      )

    answer = await_answer(request, System.monotonic_time(:millisecond) + 75_000)
    require_model_answer(answer)
    values = Regex.scan(~r/\b[0-9]+\b/, answer["answer"]) |> List.flatten()
    true = Enum.all?(~w(3 5 7), &(&1 in values))
    true = answer["citations"] != []

    originals =
      for citation <- answer["citations"] do
        {:ok, original} = Jarvis.work_evidence(@server, citation["project_id"], citation["id"])
        true = original["id"] == citation["id"]
        original
      end

    # An answer containing the right digits but citing unrelated work is
    # not sufficient. Require the original of each actual observed event.
    for {kind, value} <- [{"git_commit", "3"}, {"git_diff", "5"}, {"git_commit", "7"}] do
      true =
        includes_original?(originals, kind, value)
    end

    query_events = Enum.filter(H.Trace.snapshot(1024)["events"], &(&1["worker_id"] == request))

    true =
      Enum.any?(
        query_events,
        &(&1["event"] == "worker_started" and &1["kind"] == "work_query" and
            &1["evidence_count"] >= 3)
      )

    true =
      Enum.any?(
        query_events,
        &(&1["event"] == "citation_validation" and &1["purpose"] == "answer_work" and
            &1["check"] == "ok" and &1["status"] == "ok")
      )

    true = Enum.any?(query_events, &(&1["event"] == "worker_finished" and &1["status"] == "ok"))
    IO.puts("  " <> answer["answer"])
    IO.puts("PASS: natural-language longitudinal recall with original-evidence citations")
    request
  end

  defp verify_acquisition(events, project) do
    acquisition =
      Enum.find(events, &(&1["event"] == "checkout_started" and &1["project"] == project))

    true = is_binary(acquisition["trace"])

    true =
      Enum.any?(events, &(&1["event"] == "history_chain" and &1["trace"] == acquisition["trace"]))

    true =
      Enum.any?(
        events,
        &(&1["event"] == "checkout_admission" and &1["component"] == "runtime" and
            &1["project"] == project and &1["generation"] == acquisition["generation"] and
            &1["status"] == "ok")
      )
  end

  defp verify_interpretation(events, record) do
    context = record["id"]

    settled =
      trace_event!(events, %{
        "event" => "interpretation_finished",
        "context" => context,
        "status" => "accepted",
        "retained" => true
      })

    trace = settled["trace"]
    true = is_binary(trace)

    started =
      trace_event!(events, %{
        "event" => "interpretation_started",
        "context" => context,
        "trace" => trace
      })

    trace_event!(events, %{
      "event" => "inference_finished",
      "stage" => "provider",
      "trace" => trace
    })

    trace_event!(events, %{
      "event" => "citation_validation",
      "trace" => trace,
      "status" => "ok",
      "group_allowed" => true,
      "missing_ref_mask" => 0
    })

    verify_comparison(record, events, started)
  end

  defp trace_event!(events, expected) do
    Enum.find(events, fn event -> Map.take(event, Map.keys(expected)) == expected end) ||
      raise "missing correlated #{expected["event"]}"
  end
end

NookJarvisProductSmoke.run()
