if Code.ensure_loaded?(Jarvis) and Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule NookDesktop.JarvisCheckoutSourceTest do
    use ExUnit.Case, async: false
    alias NookDesktop.JarvisHost, as: H

    test "history preserves first-parent order and rejects discontinuities" do
      a = String.duplicate("a", 40)
      b = String.duplicate("b", 40)
      c = String.duplicate("c", 40)
      assert {:ok, [{^a, nil}, {^b, ^a}, {^c, ^b}]} = H.Scanner.parse_history("#{c} #{b}\n#{b} #{a}\n#{a}\n", nil)
      assert {:ok, [{^b, ^a}, {^c, ^b}]} = H.Scanner.parse_history("#{b} #{a}\n#{c} #{b}\n", a)
      assert {:error, :history_discontinuity} = H.Scanner.parse_history("#{c} #{a}\n", b)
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
        {output, 0} = System.cmd(git, ["-C", repo, "-c", "core.hooksPath=" <> hooks,
          "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false" | args], stderr_to_stdout: true,
          env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "NUL"}])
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
      run.(["-c", "user.name=Jarvis Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "Ten paths"])
      head = run.(["rev-parse", "HEAD"])
      config = %{dir: profile, path: Path.join(profile, "jarvis.sqlite3"), git: git, model: nil, helper: helper}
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
      pages = view["work_samples"]
        |> Enum.map(&Map.fetch!(by_id, &1))
        |> Enum.filter(&(&1["data"]["commit"] == head))
      assert Enum.sort(Enum.map(pages, &get_in(&1, ["data", "coverage", "offset"]))) == [0, 4, 8]
      assert Enum.sum(Enum.map(pages, &get_in(&1, ["data", "coverage", "included"]))) == 9
      assert Enum.sum(Enum.map(pages, &get_in(&1, ["data", "coverage", "withheld"]))) == 1
      assert Enum.any?(pages, &String.contains?(&1["data"]["text"], "path_9.ex"))
      refute Enum.any?(pages, &String.contains?(&1["data"]["text"], "fixture-withheld-marker"))
      stop_supervised!(H.Supervisor)
      assert {:ok, _} = File.rm_rf(dir)
    end

    defp wait_position(project, predicate, timeout) do
      deadline = System.monotonic_time(:millisecond) + timeout
      poll_position(project, predicate, deadline)
    end

    defp poll_position(project, predicate, deadline) do
      {:ok, position} = Jarvis.checkout_position(NookDesktop.Jarvis, project)
      cond do
        predicate.(position) -> position
        System.monotonic_time(:millisecond) >= deadline -> flunk("checkout page did not settle: #{inspect(H.Checkout.status().results)}")
        true -> Process.sleep(100); poll_position(project, predicate, deadline)
      end
    end

    test "history failures expose only bounded stage categories" do
      assert {:error, {:history_stage, :chain, :history_discontinuity}} =
        H.Scanner.history_step(:chain, {:error, :history_discontinuity})
      entry = %{model_available: true, status: %{history: {:history_unavailable,
        {:history_stage, :chain, :history_discontinuity}}}}
      assert H.Product.message(entry) =~ "chain: history_discontinuity"
      unknown = put_in(entry, [:status, :history], {:history_unavailable, {:history_stage, :commit_patch, "private diagnostic"}})
      assert H.Product.message(unknown) =~ "commit_patch: unclassified_failure"
      refute H.Product.message(unknown) =~ "private diagnostic"
    end

    test "mixed legacy context remains retained but not shown as a qualified work result" do
      anchor = %{"project_id" => "work", "record_id" => "history", "data" => %{
        "source_id" => "checkout", "representation" => "git_commit", "commit" => String.duplicate("a", 40),
        "coverage" => %{"included" => 1}, "text" => "Resource: one.ex\n+def one, do: 1\n"}}
      other = put_in(anchor, ["data", "commit"], String.duplicate("b", 40))
      other = put_in(other, ["data", "text"], "Resource: two.ex\n+def two, do: 2\n")
      mixed = %{"status" => "accepted", "context" => %{"purpose" => "interpret_work", "evidence" => [anchor, other]}}
      relevant = put_in(mixed, ["context", "evidence"], [anchor])
      view = %{"interpretations" => [mixed, relevant]}
      assert H.Product.records(view) == [relevant]
      assert H.World.latest(view).accepted == relevant
    end

    test "ordinary projection never displays timing-only commentary" do
      assert [] == H.Product.records(%{"interpretations" => [%{"status" => "accepted", "context" => %{"purpose" => "interpret_episode"}}]})
      assert H.Product.message(%{model_available: false}) =~ "unavailable"
    end
  end
end
