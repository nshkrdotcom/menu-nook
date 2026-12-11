defmodule NookDesktop.JarvisSettingsSnapshotTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.SettingsSnapshot

  @tag :tmp_dir
  test "staged, selected, lost reply and missing-selected states read only the journal selection",
       %{tmp_dir: folder} do
    old = store(folder, ~s({"schema_version":1,"profile_id":"p","route":"a"}))
    new = store(folder, ~s({"schema_version":1,"profile_id":"p","route":"b"}))

    read = fn name, max ->
      assert max == 65_536
      File.read(Path.join(folder, name))
    end

    validate = fn %{"route" => route} when route in ["a", "b"] -> :ok end

    assert {:ok, %{revision: 1, settings: %{"route" => "a"}}} =
             SettingsSnapshot.load("p", 1, old, read, validate)

    assert {:ok, %{revision: 2, settings: %{"route" => "b"}}} =
             SettingsSnapshot.load("p", 2, new, read, validate)

    assert :ok = File.rm(Path.join(folder, Base.encode16(new, case: :lower) <> ".json"))
    assert {:error, :recovery_required} = SettingsSnapshot.load("p", 2, new, read, validate)
    assert {:ok, _} = SettingsSnapshot.load("p", 1, old, read, validate)
  end

  test "exact byte digest, profile and validator must all agree" do
    original = ~s({"profile_id":"p","schema_version":1})
    digest = :crypto.hash(:sha256, original)
    valid = fn _ -> :ok end

    assert {:error, :recovery_required} =
             SettingsSnapshot.load("p", 1, digest, fn _, _ -> {:ok, original <> " "} end, valid)

    read = fn _, _ -> {:ok, original} end
    assert {:error, :recovery_required} = SettingsSnapshot.load("q", 1, digest, read, valid)

    assert {:error, :recovery_required} =
             SettingsSnapshot.load("p", 1, digest, read, fn _ -> {:error, :unsupported} end)

    assert {:error, :recovery_required} =
             SettingsSnapshot.load(
               "p",
               0,
               digest,
               fn _, _ -> flunk("invalid selector read a file") end,
               valid
             )
  end

  defp store(folder, bytes) do
    digest = :crypto.hash(:sha256, bytes)
    file = Path.join(folder, Base.encode16(digest, case: :lower) <> ".json")
    File.write!(file, bytes)
    on_exit(fn -> File.rm(file) end)
    digest
  end
end
