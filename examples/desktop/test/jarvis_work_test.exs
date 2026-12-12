defmodule NookDesktop.JarvisWorkTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.{Work, Scanner}

  @grant %{
    "project_id" => "work",
    "application" => "code",
    "resource" => "lib/work.ex",
    "retain" => true,
    "local_inference" => true
  }
  @facts %{
    "branch" => "main",
    "modified" => 1,
    "staged" => 0,
    "untracked" => 0,
    "conflicted" => 0
  }

  test "grant is exact and bounded; same-count edits produce different revisions" do
    assert Work.valid_grant?(nil)
    assert Work.valid_grant?(@grant)
    refute Work.valid_grant?(Map.put(@grant, "retain", false))
    refute Work.valid_grant?(Map.put(@grant, "application", "browser"))
    refute Work.valid_grant?(Map.put(@grant, "extra", true))

    for path <- [
          "../work.ex",
          "C:/work.ex",
          "a//b.ex",
          "a\\b.ex",
          "a/.env.txt",
          "a/COM1.txt",
          "a/credentials.txt",
          "a.exe"
        ] do
      refute Work.valid_grant?(Map.put(@grant, "resource", path))
    end

    assert {:error, :resource_withheld} = Work.sample(@grant, "password = abc", @facts)
    assert {:error, :resource_withheld} = Work.sample(@grant, String.duplicate("x", 2049), @facts)
    assert {:ok, first} = Work.sample(@grant, "def value, do: 1", @facts)
    assert {:ok, second} = Work.sample(@grant, "def value, do: 2", @facts)
    assert first["resource_id"] == second["resource_id"]
    assert first["scan"] == second["scan"]
    refute first["revision"] == second["revision"]
  end

  test "discover changed files without an application or extension allowlist" do
    hash = String.duplicate("a", 40)

    raw =
      Enum.join(
        [
          "# branch.head main",
          "1 .M N... 100644 100644 100644 #{hash} #{hash} lib/large.ex",
          "? docs/Design Notes.md",
          "? src/new.rs",
          "? Makefile",
          "? README",
          "? .env",
          "? private/key.pem",
          ""
        ],
        <<0>>
      )

    assert {:ok, facts, paths} = Scanner.work_paths(raw)
    assert facts["modified"] == 1
    assert {"lib/large.ex", :tracked} in paths
    assert {"docs/Design Notes.md", :untracked} in paths
    {first, cursor} = Work.select_paths(paths, nil)
    {second, _} = Work.select_paths(paths, cursor)

    assert MapSet.new(first ++ second) ==
             MapSet.new(Enum.filter(paths, fn {path, _} -> Work.safe_project_path?(path) end))

    assert Enum.any?(second, fn path -> path not in first end)
    refute Work.safe_project_path?("../outside.txt")
    refute Work.safe_project_path?("x/COM1.txt")
    refute Work.safe_project_path?(".env")
    refute Work.safe_project_path?("private/key.pem")
  end

  test "large acquisitions preserve original digest and state omitted content" do
    raw = String.duplicate("normal source line\n", 300) <> "actual ending"

    assert {:ok, sample} =
             Work.project_sample("work", "src/large.rs", "file_excerpt", raw, @facts)

    assert sample["application"] == nil
    assert sample["complete"] == false
    assert byte_size(sample["text"]) <= 4096
    assert sample["text"] =~ "actual ending"
    assert sample["text"] =~ "content omitted"

    assert {:ok, changed} =
             Work.project_sample(
               "work",
               "src/large.rs",
               "file_excerpt",
               String.replace(raw, "normal", "changed", global: false),
               @facts
             )

    refute sample["content_sha256"] == changed["content_sha256"]
    left = String.duplicate("a", 2500)
    right = String.duplicate("z", 2500)

    assert {:ok, middle_a} =
             Work.project_sample(
               "work",
               "large.rs",
               "file_excerpt",
               left <> "old" <> right,
               @facts
             )

    assert {:ok, middle_b} =
             Work.project_sample(
               "work",
               "large.rs",
               "file_excerpt",
               left <> "new" <> right,
               @facts
             )

    assert middle_a["revision"] == middle_b["revision"]
    refute middle_a["content_sha256"] == middle_b["content_sha256"]

    assert {:error, :resource_withheld} =
             Work.project_sample("work", "src/large.rs", "file_excerpt", "password = abc", @facts)
  end

  test "control replies never admit an application alias" do
    alias NookDesktop.JarvisHost.Wire
    host = String.duplicate("a", 32)
    body = "J4 N #{host} 7 #{host} #{host} 1 armed - code"
    raw = body <> " " <> Wire.mac(host, body) <> "\n"
    assert {:error, :invalid_frame} = Wire.response(host, host, 7, host, host, raw)
  end
end

defmodule NookDesktop.JarvisCheckoutWorkTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost, as: H
  alias Exqlite.Sqlite3, as: SQL

  test "checkout permission persists, and cannot authorize an unknown project" do
    dir = Path.join(System.tmp_dir!(), "nook-work-permission-" <> H.id())
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, db} = SQL.open(Path.join(dir, "projects.sqlite3"))

    :ok =
      SQL.execute(
        db,
        "CREATE TABLE projects(id TEXT PRIMARY KEY,path TEXT UNIQUE NOT NULL,forgetting INTEGER NOT NULL DEFAULT 0); INSERT INTO projects(id,path) VALUES ('work','fixture');"
      )

    :ok = SQL.close(db)
    config = %{dir: dir, git: nil, model: nil, helper: nil}
    config = Map.merge(config, %{registry_name: nil, checkout_owner: self()})
    registry = start_supervised!({H.Registry, config})
    assert H.Registry.checkout_policy(registry).projects == []

    {ids, logs} =
      ExUnit.CaptureLog.with_log(fn ->
        send(registry, {:unexpected, "fixture-private-payload"})
        H.Registry.ids(registry)
      end)

    assert ids == ["work"]
    assert logs =~ "Jarvis registry received unexpected message in handle_info/2"
    refute logs =~ "fixture-private-payload"
    grant = H.Work.project_grant("work")
    assert {:error, :work_permission_denied} = H.Work.acquire_project(grant, registry, nil)
    refute "unknown" in H.Registry.checkout_policy(registry).projects
    assert {:error, :checkout_grant_denied} = H.Registry.checkout_grant(registry, "unknown", true)

    assert {:error, :checkout_grant_denied} =
             Task.await(Task.async(fn -> H.Registry.checkout_grant(registry, "work", true) end))

    assert :ok = H.Registry.checkout_grant(registry, "work", true)
    assert "work" in H.Registry.checkout_policy(registry).projects
    # Permission alone is not a valid checkout. The diagnostic is specific,
    # and does not contain the registry's private path.
    assert {:error, {:work_discovery, :checkout, :invalid_checkout}} =
             H.Work.acquire_project(grant, registry, nil)

    stop_supervised!(H.Registry)

    registry = start_supervised!({H.Registry, config})
    assert "work" in H.Registry.checkout_policy(registry).projects
    assert :ok = H.Registry.checkout_grant(registry, "work", false)
    refute "work" in H.Registry.checkout_policy(registry).projects
    assert :ok = H.Registry.remove(registry, "work")
    refute "work" in H.Registry.checkout_policy(registry).projects
    # Supervisor shutdown must release SQLite before the directory is reused.
    stop_supervised!(H.Registry)
    assert {:ok, _} = File.rm_rf(dir)
    refute File.exists?(dir)
  end

  @tag :live
  @tag :slow
  @tag reason:
         "Only the Windows helper and a real Git checkout exercise native path validation and process delivery."
  test "actual Windows helper discovers a changed large tracked file and new file" do
    assert match?({:win32, _}, :os.type())
    git = System.fetch_env!("NOOK_JARVIS_GIT")
    helper = System.fetch_env!("NOOK_TEST_HELPER")
    dir = Path.join(System.tmp_dir!(), "nook-work-native-" <> H.id())
    repo = Path.join(dir, "repo")
    profile = Path.join(dir, "profile")
    hooks = Path.join(dir, "hooks")
    Enum.each([repo, profile, hooks], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf!(dir) end)

    run = fn args ->
      {_, 0} =
        System.cmd(
          git,
          ["-C", repo, "-c", "core.hooksPath=" <> hooks, "-c", "commit.gpgsign=false" | args],
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "NUL"}]
        )
    end

    run.(["init"])
    source = String.duplicate("// existing source line\n", 300)
    File.write!(Path.join(repo, "large.rs"), source <> "fn value() -> i32 { 1 }\n")
    run.(["add", "large.rs"])

    run.([
      "-c",
      "user.name=Jarvis Fixture",
      "-c",
      "user.email=fixture@example.invalid",
      "commit",
      "-m",
      "fixture"
    ])

    File.write!(Path.join(repo, "large.rs"), source <> "fn value() -> i32 { 2 }\n")
    File.write!(Path.join(repo, "new file.md"), String.duplicate("new document line\n", 300))
    config = %{dir: profile, git: git, model: nil, helper: helper}
    config = Map.merge(config, %{registry_name: nil, checkout_owner: self()})
    registry = start_supervised!({H.Registry, config})
    # The registry traps exits to close SQLite on supervisor shutdown. Its
    # synchronous scanner must not report normal helper exits as errors.
    {{:ok, project, :new}, logs} =
      ExUnit.CaptureLog.with_log(fn ->
        result = H.Registry.enroll(registry, repo)
        _ = H.Registry.ids(registry)
        result
      end)

    refute logs =~ "received unexpected message in handle_info/2"
    assert {:error, :work_permission_denied} = H.Work.acquire_history(project, nil, registry)
    assert :ok = H.Registry.checkout_grant(registry, project, true)
    assert {:ok, historical, 0} = H.Work.acquire_history(project, nil, registry)
    assert historical["representation"] == "git_commit"
    assert historical["coverage"]["included"] == 1
    assert historical["text"] =~ "large.rs"
    assert Jarvis.Observation.work_sample?(historical)
    assert {:ok, nil, 0} = H.Work.acquire_history(project, historical["commit"], registry)
    assert :ok = H.Registry.checkout_grant(registry, project, false)
    grant = H.Work.project_grant(project)
    assert {:error, :work_permission_denied} = H.Work.acquire_project(grant, registry, nil)
    assert :ok = H.Registry.checkout_grant(registry, project, true)
    assert project in H.Registry.checkout_policy(registry).projects

    # Exercise the actual native status, detailed discovery and diff
    # boundaries before the integrated worker. A failure identifies the
    # exact acquisition stage, without exposing private Git output.
    assert {:ok, root, ^config, facts, paths} = H.Scanner.work_changes(project, registry)
    assert facts["modified"] == 1
    assert {"large.rs", :tracked} in paths
    assert {"new file.md", :untracked} in paths
    assert {:ok, diff} = H.Scanner.work_diff(root, config, "large.rs")
    assert diff =~ "+fn value() -> i32 { 2 }"

    assert {:error, {:exit_status, 10}} =
             H.Process.run(
               helper,
               ["--jarvis-work-status", Path.join(dir, "missing-git.exe"), root],
               report_exit: true
             )

    assert {:ok, samples, _, :sample_admitted, _, manifest} =
             H.Work.acquire_project(grant, registry, nil)

    assert manifest.project_id == project
    assert manifest.complete
    assert manifest.resources == Enum.sort(Enum.map(samples, & &1["resource_id"]))

    tracked = Enum.find(samples, &(&1["label"] == "large.rs"))
    new = Enum.find(samples, &(&1["label"] == "new file.md"))
    assert tracked["representation"] == "git_diff"
    assert tracked["text"] =~ "+fn value() -> i32 { 2 }"
    assert new["representation"] == "file_excerpt"
    assert new["complete"] == false
    assert Enum.all?(samples, &is_nil(&1["application"]))
    assert :ok = H.Registry.checkout_grant(registry, project, false)
    assert {:error, :work_permission_denied} = H.Work.acquire_project(grant, registry, nil)
    stop_supervised!(H.Registry)
    assert {:ok, _} = File.rm_rf(dir)
    refute File.exists?(dir)
  end
end
