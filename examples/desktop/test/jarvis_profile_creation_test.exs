if Code.ensure_loaded?(Jarvis.ProfileGate) do
  defmodule NookDesktop.JarvisProfileCreationTest do
    use ExUnit.Case, async: true
    alias NookDesktop.JarvisHost.JournalProfile
    alias Jarvis.Journal.Database
    alias NookDesktop.JarvisHost, as: H

    defp fixture do
      dir = Path.expand(H.id(), System.tmp_dir!())
      File.mkdir!(dir)

      on_exit(fn ->
        for path <- Path.wildcard(Path.join(dir, "profile/journal*.sqlite3")) do
          assert :ok = Database.seal(path)
        end

        File.rm_rf!(dir)
      end)

      root = Path.join(dir, "profile")
      guard = root <> ".guard"

      helper =
        case :os.type() do
          {:win32, _} ->
            for path <- [root, guard] do
              File.mkdir!(path)

              {_, 0} =
                System.cmd("icacls", [
                  path,
                  "/inheritance:r",
                  "/grant:r",
                  System.fetch_env!("USERNAME") <> ":(OI)(CI)F"
                ])
            end

            System.fetch_env!("NOOK_TEST_HELPER")

          _ ->
            for path <- [root, guard] do
              File.mkdir!(path)
              File.chmod!(path, 0o700)
            end

            nil
        end

      for name <- ~w(settings delivery imports jobs backups) do
        path = Path.join(root, name)
        File.mkdir!(path)
        if is_nil(helper), do: File.chmod!(path, 0o700)
      end

      profile = Path.join(root, "profile.json")
      File.write!(profile, "{}")
      if is_nil(helper), do: File.chmod!(profile, 0o600)

      JournalProfile.configured(
        %{dir: root, helper: helper, model: nil, models: [], qualified_models: []},
        %{}
      )
    end

    test "profile reopen checks independent guard and immutable settings" do
      config = fixture()
      guard = config.guard_dir
      assert {:ok, p} = JournalProfile.open(config)
      assert :ok = Database.close(p.db)
      assert {:ok, reopened} = JournalProfile.open(config)
      assert reopened.profile == p.profile
      assert reopened.guard == p.guard
      assert :ok = Database.close(reopened.db)
      File.rm!(Path.join(guard, "guard.json"))
      assert {:error, :recovery_required} = JournalProfile.open(config)
    end

    test "managed restore authenticates an exact snapshot and publishes a fresh store" do
      config = fixture()
      root = config.dir
      guard = config.guard_dir
      assert {:ok, p} = JournalProfile.open(config)
      assert {:ok, snapshot} = H.Backup.create(config, p)
      assert {:ok, preview} = H.Backup.preview(config, p, snapshot.id)
      assert {:ok, bytes} = H.PrivateFiles.read(config, guard, "guard")
      assert {:ok, :restart_required} = H.Backup.stage(config, p, JSON.decode!(bytes), preview, 0)
      assert :ok = Database.close(p.db)
      assert {:ok, reopened} = JournalProfile.open(config)

      assert reopened.profile == p.profile and reopened.guard == p.guard and
               reopened.store != p.store

      assert not File.exists?(Path.join(root, "journal.sqlite3"))
      assert :ok = Database.close(reopened.db)
      assert {:ok, again} = JournalProfile.open(config)
      assert again.store == reopened.store
      assert :ok = Database.close(again.db)
    end

    test "service selection and purpose enrollment are independent" do
      stream = {"desktop", "native", "measured"}

      config =
        JournalProfile.configured(
          %{dir: "/fixture", helper: nil, model: nil, models: [], qualified_models: []},
          %{}
        )

      assert %{saved_read: false, interpret_granted: false, project: false} =
               config.live_grants[stream]

      {_, grants} =
        JournalProfile.source_purposes(config.descriptors, config.live_grants, [
          %{"stream" => Tuple.to_list(stream), "purposes" => ["saved_read"]}
        ])

      assert %{saved_read: true, interpret_granted: false, project: false} = grants[stream]
    end

    test "protected creation intent recovers before manifest publication" do
      config = fixture()
      root = config.dir
      guard = config.guard_dir
      assert {:ok, p} = JournalProfile.open(config)
      assert :ok = Database.close(p.db)
      assert {:ok, manifest_bytes} = H.PrivateFiles.read(config, root, "manifest")
      manifest = JSON.decode!(manifest_bytes)
      assert {:ok, guard_bytes} = H.PrivateFiles.read(config, guard, "guard")

      creating =
        JSON.decode!(guard_bytes)
        |> Map.merge(%{
          "phase" => "creating",
          "pending" => %{"snapshot" => manifest["snapshot"], "identity" => manifest["identity"]}
        })

      assert :ok = H.PrivateFiles.write(config, guard, "guard", JSON.encode!(creating))
      File.rm!(Path.join(root, "journal-profile.json"))
      assert {:ok, reopened} = JournalProfile.open(config)

      assert reopened.profile == p.profile and reopened.store == p.store and
               reopened.guard == p.guard

      assert :ok = Database.close(reopened.db)
    end
  end
end
