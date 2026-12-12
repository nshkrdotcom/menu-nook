if Code.ensure_loaded?(Jarvis) and Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule NookDesktop.JarvisCheckoutSourceTest do
    use ExUnit.Case, async: false
    alias NookDesktop.JarvisHost, as: H

    test "history preserves first-parent order and rejects discontinuities" do
      a = String.duplicate("a", 40)
      b = String.duplicate("b", 40)
      c = String.duplicate("c", 40)

      assert {:ok, [{^a, nil}, {^b, ^a}, {^c, ^b}]} =
               H.Scanner.parse_history("#{c} #{b}\n#{b} #{a}\n#{a}\n", nil)

      assert {:ok, [{^b, ^a}, {^c, ^b}]} = H.Scanner.parse_history("#{b} #{a}\n#{c} #{b}\n", a)
      assert {:error, :history_discontinuity} = H.Scanner.parse_history("#{c} #{a}\n", b)

      assert {:error, :history_not_current_first_parent} =
               H.Scanner.parse_history("#{c} #{a}\n", b, c, true)

      assert {:error, :history_discontinuity} = H.Scanner.parse_history("#{c} #{a}\n", b, a, true)

      assert {:error, :history_discontinuity} =
               H.Scanner.parse_history("#{a}\n#{c} #{b}\n", b, c, true)

      assert {:error, :history_discontinuity} =
               H.Scanner.parse_history("#{a}\n#{a} #{a}\n", b, a, true)

      assert {:error, :invalid_history} = H.Scanner.parse_history("#{c} #{a}", b, c, true)
      assert {:error, :invalid_history} = H.Scanner.parse_history("#{c} #{a}", a)
      assert {:ok, ^c} = H.Scanner.parse_head("# branch.oid #{c}\0# branch.head main\0")
      assert :ok = H.Scanner.history_tip([{c, b}], b, c)
      assert {:error, :history_discontinuity_or_changed} = H.Scanner.history_tip([], c, b)
    end

    @tag :real_checkout
    @tag timeout: 180_000
    test "automatic history pages reach all ten paths across coordinator restart" do
      assert match?({:win32, _}, :os.type())
      git = System.fetch_env!("NOOK_JARVIS_TEST_GIT")
      helper = System.fetch_env!("NOOK_JARVIS_TEST_NATIVE")
      dir = Path.join(System.tmp_dir!(), "nook-history-pages-" <> H.id())
      repo = Path.join(dir, "repo")
      profile = Path.join(dir, "profile")
      hooks = Path.join(dir, "hooks")
      Enum.each([repo, profile, hooks], &File.mkdir_p!/1)
      on_exit(fn -> File.rm_rf!(dir) end)

      run = fn args ->
        {output, 0} =
          System.cmd(
            git,
            [
              "-C",
              repo,
              "-c",
              "core.hooksPath=" <> hooks,
              "-c",
              "commit.gpgsign=false",
              "-c",
              "core.autocrlf=false" | args
            ],
            stderr_to_stdout: true,
            env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "NUL"}]
          )

        String.trim(output)
      end

      run.(["init", "-b", "main"])

      for i <- 1..9 do
        name = "path_#{i}.ex"
        File.write!(Path.join(repo, name), "defmodule Part#{i} do\n  def value, do: #{i}\nend\n")
      end

      # Deliberately excluded path, no real secret. Coverage must count it as
      # withheld, not retain its contents, and still examine the ninth file.
      File.write!(Path.join(repo, "private.txt"), "fixture-withheld-marker\n")
      run.(["add", "."])

      run.([
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "Ten paths"
      ])

      head = run.(["rev-parse", "HEAD"])

      config = %{
        dir: profile,
        path: Path.join(profile, "jarvis.sqlite3"),
        git: git,
        model: nil,
        helper: helper
      }

      start_supervised!({H.Registry, config})
      assert {:ok, project, :new} = H.Registry.enroll(repo)
      assert :ok = H.Registry.checkout_grant(project, true)
      stop_supervised!(H.Registry)
      start_supervised!({H.Supervisor, config})
      # Revoke, disconnect or restart cannot advance the durable cursor by
      # merely completing host-side reads. Stop after the first admitted page.
      first = wait_position(project, fn row -> is_map(row["progress"]) end, 100_000)
      assert first["frontier"] == nil
      stop_supervised!(H.Supervisor)
      start_supervised!({H.Supervisor, config})

      assert %{"frontier" => ^head, "progress" => nil} =
               wait_position(project, &(&1["frontier"] == head), 100_000)

      assert {:ok, view} = Jarvis.world_model(NookDesktop.Jarvis, project)
      by_id = Map.new(view["evidence"], &{&1["id"], &1})

      pages =
        view["work_samples"]
        |> Enum.map(&Map.fetch!(by_id, &1))
        |> Enum.filter(&(&1["data"]["commit"] == head))

      assert Enum.sort(Enum.map(pages, &get_in(&1, ["data", "coverage", "offset"]))) == [0, 4, 8]
      assert Enum.sum(Enum.map(pages, &get_in(&1, ["data", "coverage", "included"]))) == 9
      assert Enum.sum(Enum.map(pages, &get_in(&1, ["data", "coverage", "withheld"]))) == 1
      assert Enum.any?(pages, &String.contains?(&1["data"]["text"], "path_9.ex"))
      refute Enum.any?(pages, &String.contains?(&1["data"]["text"], "fixture-withheld-marker"))
      # A genuine local amend replaces an already admitted revision. Keep the
      # original and the root evidence, and resume only from the verified base.
      File.write!(Path.join(repo, "extra.ex"), "defmodule Extra do\n  def value, do: 10\nend\n")
      run.(["add", "extra.ex"])

      run.([
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "Extra value"
      ])

      old = run.(["rev-parse", "HEAD"])
      assert %{"frontier" => ^old} = wait_position(project, &(&1["frontier"] == old), 100_000)
      File.write!(Path.join(repo, "extra.ex"), "defmodule Extra do\n  def value, do: 11\nend\n")
      run.(["add", "extra.ex"])

      run.([
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "--amend",
        "-qm",
        "Amended extra value"
      ])

      replacement = run.(["rev-parse", "HEAD"])
      refute replacement == old

      assert %{
               "frontier" => ^replacement,
               "reconciliation" => %{
                 "previous" => ^old,
                 "base" => ^head,
                 "head" => ^replacement,
                 "count" => 1
               }
             } =
               wait_position(project, &(&1["frontier"] == replacement), 100_000)

      events = H.Trace.snapshot(1024)["events"]

      assert Enum.any?(
               events,
               &(&1["event"] == "history_chain" and &1["check"] == "frontier_not_first_parent" and
                   &1["frontier"] == old and &1["head"] == replacement and
                   &1["first_parent"] == head and &1["project"] == project)
             )

      assert Enum.any?(
               events,
               &(&1["event"] == "history_reconciled" and &1["component"] == "runtime" and
                   &1["base"] == head and &1["frontier"] == old and &1["retained"] == true)
             )

      refute JSON.encode!(H.Trace.snapshot()) =~ "fixture-withheld-marker"
      stop_supervised!(H.Supervisor)
      start_supervised!({H.Supervisor, config})

      assert {:ok,
              %{
                "frontier" => ^replacement,
                "reconciliation" => %{"previous" => ^old, "base" => ^head}
              }} =
               Jarvis.checkout_position(NookDesktop.Jarvis, project)

      assert {:ok, view} = Jarvis.world_model(NookDesktop.Jarvis, project)
      by_id = Map.new(view["evidence"], &{&1["id"], &1})
      commits = Enum.map(view["work_samples"], &Map.fetch!(by_id, &1)["data"]["commit"])
      assert Enum.all?([head, old, replacement], &(&1 in commits))
      stop_supervised!(H.Supervisor)
      assert {:ok, _} = File.rm_rf(dir)
    end

    test "retained gap scheduling rotates past an unavailable revision" do
      a = %{"commit" => String.duplicate("a", 40)}
      b = %{"commit" => String.duplicate("b", 40)}
      c = %{"commit" => String.duplicate("c", 40)}
      assert H.Checkout.next_backfill([a, b, c], nil) == a
      assert H.Checkout.next_backfill([a, b, c], a["commit"]) == b
      assert H.Checkout.next_backfill([a, c], b["commit"]) == c
      assert H.Checkout.next_backfill([a, b], c["commit"]) == a
      assert H.Checkout.next_backfill([], a["commit"]) == nil
    end

    @tag :real_checkout
    @tag timeout: 180_000
    test "retained legacy commit is backfilled across restart without rewinding HEAD" do
      assert match?({:win32, _}, :os.type())
      git = System.fetch_env!("NOOK_JARVIS_TEST_GIT")
      helper = System.fetch_env!("NOOK_JARVIS_TEST_NATIVE")
      dir = Path.join(System.tmp_dir!(), "nook-history-repair-" <> H.id())
      repo = Path.join(dir, "repo")
      profile = Path.join(dir, "profile")
      hooks = Path.join(dir, "hooks")
      Enum.each([repo, profile, hooks], &File.mkdir_p!/1)
      on_exit(fn -> File.rm_rf!(dir) end)

      run = fn args ->
        {output, 0} =
          System.cmd(
            git,
            [
              "-C",
              repo,
              "-c",
              "core.hooksPath=" <> hooks,
              "-c",
              "commit.gpgsign=false",
              "-c",
              "core.autocrlf=false" | args
            ],
            stderr_to_stdout: true,
            env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "NUL"}]
          )

        String.trim(output)
      end

      run.(["init", "-b", "main"])

      for i <- 1..5 do
        File.write!(
          Path.join(repo, "path_#{i}.ex"),
          "defmodule Part#{i} do\n  def value, do: #{i}\nend\n"
        )
      end

      File.write!(Path.join(repo, "private.txt"), "fixture-repair-withheld-marker\n")
      run.(["add", "."])

      run.([
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "Legacy sampled paths"
      ])

      old = run.(["rev-parse", "HEAD"])

      config = %{
        dir: profile,
        path: Path.join(profile, "jarvis.sqlite3"),
        git: git,
        model: nil,
        helper: helper
      }

      start_supervised!({H.Registry, config})
      assert {:ok, project, :new} = H.Registry.enroll(repo)
      assert :ok = H.Registry.checkout_grant(project, true)
      # Seed an actual native-acquired page using the old coverage contract.
      # Only this disposable migration fixture uses direct source admission.
      assert {:ok, page, 0} = H.Work.acquire_history(project, nil, H.Registry)
      assert page["commit"] == old and page["coverage"]["included"] == 4

      legacy =
        put_in(page, ["coverage"], %{
          "paths" => 6,
          "included" => 4,
          "withheld" => 2,
          "partial" => true
        })

      {:ok, seeded} =
        Jarvis.start_link(
          profile: "desktop",
          sources: ["checkout"],
          checkout_source: "checkout",
          projects: [project],
          store: {Jarvis.Store.SQLite, config.path}
        )

      try do
        assert :ok = Jarvis.configure_checkout(seeded, [project])
        {:ok, gen} = Jarvis.connect_source(seeded, "checkout")

        assert :ok =
                 Jarvis.ingest(seeded, %Jarvis.Observation{
                   source_id: "checkout",
                   generation: gen,
                   sequence: 1,
                   kind: :checkout_commit,
                   data: %{project_id: project, sample: legacy, previous: nil}
                 })
      after
        GenServer.stop(seeded)
      end

      # An amended immutable root is not on the replacement first-parent
      # chain. Distinguish this proof from a moving frontier, then restore
      # the original disposable fixture so the existing repair still runs.
      candidate = %{"commit" => old, "parent" => nil, "paths" => 6, "next" => 0}

      run.([
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "--amend",
        "-qm",
        "Superseded legacy sample"
      ])

      replacement = run.(["rev-parse", "HEAD"])
      refute replacement == old

      assert {:error, {:history_stage, :chain, :history_not_current_first_parent}} =
               H.Work.acquire_backfill(project, replacement, H.Registry, candidate)

      assert {:error, :checkout_frontier_changed} =
               H.Work.acquire_backfill(project, old, H.Registry, candidate)

      run.(["reset", "--hard", old])
      assert {:ok, restored} = H.Work.acquire_backfill(project, old, H.Registry, candidate)
      assert restored["commit"] == old and restored["coverage"]["offset"] == 0
      stop_supervised!(H.Registry)
      File.write!(Path.join(repo, "later.ex"), "defmodule Later do\n  def value, do: 42\nend\n")
      run.(["add", "later.ex"])

      run.([
        "-c",
        "user.name=Jarvis Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-qm",
        "New live revision"
      ])

      head = run.(["rev-parse", "HEAD"])
      start_supervised!({H.Supervisor, config})

      first =
        wait_position(
          project,
          fn row ->
            row["frontier"] == head and get_in(row, ["backfill", "candidate", "next"]) == 4
          end,
          100_000
        )

      assert first["backfill"]["candidate"]["commit"] == old
      assert first["coverage"]["path_coverage_complete"]
      stop_supervised!(H.Supervisor)
      start_supervised!({H.Supervisor, config})

      assert %{
               "frontier" => ^head,
               "backfill" => %{"status" => "no_retained_gaps", "incomplete_commits" => 0}
             } =
               wait_position(
                 project,
                 fn row -> row["backfill"]["status"] == "no_retained_gaps" end,
                 100_000
               )

      assert {:ok, view} = Jarvis.world_model(NookDesktop.Jarvis, project)
      by_id = Map.new(view["evidence"], &{&1["id"], &1})
      rows = Enum.map(view["work_samples"], &Map.fetch!(by_id, &1))
      prior = Enum.filter(rows, &(&1["data"]["commit"] == old))
      pages = Enum.filter(prior, &is_integer(get_in(&1, ["data", "coverage", "offset"])))
      assert length(prior) == 3
      assert Enum.sort(Enum.map(pages, &get_in(&1, ["data", "coverage", "offset"]))) == [0, 4]
      assert Enum.sum(Enum.map(pages, &get_in(&1, ["data", "coverage", "included"]))) == 5
      assert Enum.sum(Enum.map(pages, &get_in(&1, ["data", "coverage", "withheld"]))) == 1
      assert Enum.any?(pages, &String.contains?(&1["data"]["text"], "path_5.ex"))

      refute Enum.any?(
               rows,
               &String.contains?(&1["data"]["text"], "fixture-repair-withheld-marker")
             )

      events = H.Trace.snapshot(1024)["events"]

      assert Enum.any?(
               events,
               &(&1["event"] == "checkout_admission" and &1["kind"] == "checkout_backfill" and
                   &1["component"] == "runtime" and &1["commit"] == old and &1["offset"] == 4 and
                   &1["status"] == "ok")
             )

      refute JSON.encode!(H.Trace.snapshot()) =~ "fixture-repair-withheld-marker"
      stop_supervised!(H.Supervisor)
      assert {:ok, _} = File.rm_rf(dir)
    end

    @tag :real_checkout
    @tag timeout: 180_000
    test "older first-parent history beyond bootstrap and split working changes" do
      git = System.fetch_env!("NOOK_JARVIS_TEST_GIT")
      helper = System.fetch_env!("NOOK_JARVIS_TEST_NATIVE")
      dir = Path.join(System.tmp_dir!(), "nook-older-history-" <> H.id())
      repo = Path.join(dir, "repo")
      profile = Path.join(dir, "profile")
      hooks = Path.join(dir, "hooks")
      Enum.each([repo, profile, hooks], &File.mkdir_p!/1)
      on_exit(fn -> File.rm_rf!(dir) end)

      run = fn args ->
        {out, 0} =
          System.cmd(
            git,
            [
              "-C",
              repo,
              "-c",
              "core.hooksPath=" <> hooks,
              "-c",
              "commit.gpgsign=false",
              "-c",
              "core.autocrlf=false" | args
            ],
            stderr_to_stdout: true,
            env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "NUL"}]
          )

        String.trim(out)
      end

      run.(["init", "-b", "main"])

      for n <- 1..14 do
        File.write!(
          Path.join(repo, "policy.ex"),
          "defmodule Policy do\n  def limit, do: #{n}\nend\n"
        )

        run.(["add", "policy.ex"])

        run.([
          "-c",
          "user.name=Jarvis Fixture",
          "-c",
          "user.email=fixture@example.invalid",
          "commit",
          "-qm",
          "Version #{n}"
        ])
      end

      head = run.(["rev-parse", "HEAD"])
      root = run.(["rev-list", "--max-parents=0", "HEAD"])

      config = %{
        dir: profile,
        path: Path.join(profile, "jarvis.sqlite3"),
        git: git,
        model: nil,
        helper: helper
      }

      start_supervised!({H.Registry, config})
      {:ok, project, :new} = H.Registry.enroll(repo)
      :ok = H.Registry.checkout_grant(project, true)
      assert {:ok, 13} = H.Scanner.first_parent_distance(repo, config, head, root)
      assert {:ok, ^root} = H.Scanner.ancestor_at(repo, config, head, 13)
      assert {:ok, nil} = H.Scanner.parent_at(repo, config, root)
      File.write!(Path.join(repo, "policy.ex"), "defmodule Policy do\n  def limit, do: 15\nend\n")
      run.(["add", "policy.ex"])
      File.write!(Path.join(repo, "policy.ex"), "defmodule Policy do\n  def limit, do: 16\nend\n")
      assert {:ok, {staged, unstaged}} = H.Scanner.split_diff(repo, config, "policy.ex")
      assert staged =~ "def limit, do: 15"
      assert unstaged =~ "def limit, do: 16"
      stop_supervised!(H.Registry)
      start_supervised!({H.Supervisor, config})

      position =
        wait_position(
          project,
          &(&1["frontier"] == head and get_in(&1, ["older", "state"]) == "complete"),
          150_000
        )

      assert position["older"]["child"] == root
      {:ok, page} = Jarvis.memory_page(NookDesktop.Jarvis, project, limit: 31)

      commits =
        for row <- page["records"],
            row["data"]["representation"] == "git_commit",
            do: row["data"]["commit"]

      assert length(Enum.uniq(commits)) == 14
      stop_supervised!(H.Supervisor)
      start_supervised!({H.Supervisor, config})

      assert %{"older" => %{"state" => "complete"}} =
               wait_position(project, &(&1["frontier"] == head), 15_000)
    end

    defp wait_position(project, predicate, timeout) do
      deadline = System.monotonic_time(:millisecond) + timeout
      poll_position(project, predicate, deadline)
    end

    defp poll_position(project, predicate, deadline) do
      {:ok, position} = Jarvis.checkout_position(NookDesktop.Jarvis, project)

      cond do
        predicate.(position) ->
          position

        System.monotonic_time(:millisecond) >= deadline ->
          H.Trace.print()
          flunk("checkout page did not settle: #{inspect(H.Checkout.status().results)}")

        true ->
          Process.sleep(100)
          poll_position(project, predicate, deadline)
      end
    end

    test "qualification receipt projection distinguishes outcomes" do
      entry = %{position: %{"verification" => %{"data" => %{"outcome" => "failed"}}}}
      assert H.Product.longitudinal_message(entry) =~ "Executed qualification failed"
      refute H.Product.longitudinal_message(entry) =~ "Executed qualification passed"
      entry = put_in(entry[:position]["verification"]["data"]["outcome"], "passed")
      assert H.Product.longitudinal_message(entry) =~ "Executed qualification passed"
    end

    test "off-chain deferral is scoped to the exact frontier and expires" do
      a = String.duplicate("a", 40)
      b = String.duplicate("b", 40)
      c = String.duplicate("c", 40)
      gap = %{"commit" => a, "paths" => 7, "next" => 0}
      other = %{"commit" => b, "paths" => 9, "next" => 4}
      proof = %{frontier: c, commits: [a], expires_at: 500}
      assert {[other], [a]} == H.Checkout.partition_backfills([gap, other], c, proof, 499)
      assert {[], [a]} == H.Checkout.partition_backfills([gap], c, proof, 499)
      assert {[gap, other], []} == H.Checkout.partition_backfills([gap, other], b, proof, 499)
      assert {[gap, other], []} == H.Checkout.partition_backfills([gap, other], c, proof, 500)
      assert {[other], []} == H.Checkout.partition_backfills([other], c, proof, 499)

      entry = %{
        model_available: true,
        status: %{
          history: :current,
          observed_frontier: c,
          working: :no_changed_files,
          off_chain: [a]
        },
        position: %{
          "frontier" => c,
          "progress" => nil,
          "coverage" => %{},
          "backfill" => %{
            "status" => "pending",
            "incomplete_commits" => 1,
            "work_samples" => 10,
            "capacity" => 256,
            "candidate" => gap,
            "candidates" => [gap]
          }
        }
      }

      message = H.Product.position_message(entry)
      assert message =~ "Retained history repair: off_current_chain; 1 incomplete revisions"
      assert message =~ "outside observed first-parent chain (retained, not reacquired)"
      refute message =~ "first retained gap"
      entry = put_in(entry[:status][:observed_frontier], b)
      message = H.Product.position_message(entry)
      assert message =~ "Retained history repair: pending"
      assert message =~ "first retained gap"
      refute message =~ "outside observed first-parent chain"
    end

    test "history reconciliation needs a retained base on the verified first-parent chain" do
      a = String.duplicate("a", 40)
      b = String.duplicate("b", 40)
      c = String.duplicate("c", 40)
      assert {:ok, ^a, ^c} = H.Work.recovery_base([{a, nil}, {c, a}], b, [a, b])

      assert {:error, :frontier_still_reachable} =
               H.Work.recovery_base([{a, nil}, {b, a}], b, [a])

      assert {:error, :no_verified_retained_base} = H.Work.recovery_base([{c, nil}], b, [a, b])
    end

    test "history failures expose only bounded stage categories" do
      assert {:error, {:history_stage, :chain, :history_discontinuity}} =
               H.Scanner.history_step(:chain, {:error, :history_discontinuity})

      entry = %{
        model_available: true,
        status: %{
          history: {:history_unavailable, {:history_stage, :chain, :history_discontinuity}}
        }
      }

      assert H.Product.message(entry) =~ "chain: history_discontinuity"

      unknown =
        put_in(
          entry,
          [:status, :history],
          {:history_unavailable, {:history_stage, :commit_patch, "private diagnostic"}}
        )

      assert H.Product.message(unknown) =~ "commit_patch: unclassified_failure"
      refute H.Product.message(unknown) =~ "private diagnostic"
    end

    test "mixed legacy context remains retained but not shown as a qualified work result" do
      anchor = %{
        "project_id" => "work",
        "record_id" => "history",
        "data" => %{
          "source_id" => "checkout",
          "representation" => "git_commit",
          "commit" => String.duplicate("a", 40),
          "coverage" => %{"included" => 1},
          "text" => "Resource: one.ex\n+def one, do: 1\n"
        }
      }

      other = put_in(anchor, ["data", "commit"], String.duplicate("b", 40))
      other = put_in(other, ["data", "text"], "Resource: two.ex\n+def two, do: 2\n")

      mixed = %{
        "status" => "accepted",
        "context" => %{"purpose" => "interpret_work", "evidence" => [anchor, other]}
      }

      relevant = put_in(mixed, ["context", "evidence"], [anchor])
      view = %{"interpretations" => [mixed, relevant]}
      assert H.Product.records(view) == [relevant]
      assert H.World.latest(view).accepted == relevant
    end

    test "retained results do not qualify an advancing or blocked live frontier" do
      commit = String.duplicate("a", 40)

      entry = %{
        model_available: true,
        status: %{history: {:reconciled, commit, commit}, working: :no_changed_files},
        position: %{
          "frontier" => commit,
          "progress" => nil,
          "coverage" => %{
            "target" => commit,
            "retained_pages" => 2,
            "semantic_pages" => 2,
            "accepted_pages" => 1,
            "paths" => 9,
            "contiguous_examined" => 4
          }
        }
      }

      assert %{history: "advancing", tip: "pending", working: "clean"} = H.Product.progress(entry)
      assert H.Product.position_message(entry) =~ "4/9 contiguous paths examined"

      entry =
        put_in(entry[:status], %{
          history: :current,
          observed_frontier: commit,
          working: :no_changed_files
        })

      assert %{history: "current", tip: "pending"} = H.Product.progress(entry)
      entry = put_in(entry[:position]["coverage"]["accepted_pages"], 2)
      assert %{history: "current", tip: "accepted"} = H.Product.progress(entry)
      entry = put_in(entry[:position]["frontier"], String.duplicate("b", 40))
      assert %{history: "blocked"} = H.Product.progress(entry)
    end

    test "durable terminal page is blocked rather than pending and keeps exact attempt metadata" do
      commit = String.duplicate("a", 40)
      anchor = String.duplicate("b", 64)
      context = String.duplicate("c", 64)

      page = %{
        "anchor" => anchor,
        "offset" => 0,
        "status" => "terminal",
        "queued" => false,
        "active" => false,
        "attempts" => [
          %{
            "context" => context,
            "status" => "failed",
            "attempts" => 2,
            "reason" => "invalid_interpretation_anchor",
            "settled_at_ms" => 1_700_000_000_000,
            "evidence_count" => 2
          }
        ]
      }

      entry = %{
        model_available: true,
        status: %{history: :current, observed_frontier: commit, working: :no_changed_files},
        position: %{
          "frontier" => commit,
          "progress" => nil,
          "coverage" => %{
            "target" => commit,
            "retained_pages" => 2,
            "semantic_pages" => 2,
            "accepted_pages" => 1,
            "page_states" => [page, %{"status" => "accepted"}],
            "scheduler" => "available"
          }
        }
      }

      assert %{history: "current", tip: "blocked", working: "clean"} = H.Product.progress(entry)
      message = H.Product.target_status_message(entry)
      assert message =~ anchor
      assert message =~ context
      assert message =~ "invalid_interpretation_anchor"
      assert message =~ "attempt 2"
      assert message =~ "offset 0"

      pending =
        put_in(entry[:position]["coverage"]["page_states"], [
          Map.put(page, "status", "retry_wait")
        ])

      assert %{tip: "pending"} = H.Product.progress(pending)
      assert H.Product.target_status_message(pending) =~ "retry_wait"
    end

    test "trace printing retains early failure through a long routine scan tail" do
      rows =
        [%{"seq" => 1, "event" => "interpretation_finished", "status" => "failed"}] ++
          Enum.map(2..201, &%{"seq" => &1, "event" => "checkout_finished", "status" => "current"}) ++
          [%{"seq" => 202, "event" => "git_command", "status" => "ok"}]

      {selected, counts} = H.Trace.print_selection(rows)
      assert Enum.map(selected, & &1["seq"]) == [1 | Enum.to_list(170..201)]

      assert counts == %{
               "omitted_by_print_filter" => 1,
               "omitted_by_print_limit" => 168,
               "important_events" => 1,
               "printed_important_events" => 1
             }
    end

    test "ordinary projection never displays timing-only commentary" do
      assert [] ==
               H.Product.records(%{
                 "interpretations" => [
                   %{"status" => "accepted", "context" => %{"purpose" => "interpret_episode"}}
                 ]
               })

      assert H.Product.message(%{model_available: false}) =~ "unavailable"
    end
  end
end
