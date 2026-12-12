defmodule NookDesktop.JarvisHost.Backup do
  @moduledoc "Stopped-profile snapshots and a forward-fenced, staged restore."
  alias NookDesktop.JarvisHost, as: H
  alias H.PrivateFiles, as: F
  alias Jarvis.Journal.{Database, Recovery}

  @keys ~w(schema backup profile store guard config_rev config_digest release database cut counts settings locators identity)

  def active_path(c, manifest, store) do
    true = id?(store)

    name =
      if store == manifest["store"],
        do: "journal.sqlite3",
        else: "journal-" <> store <> ".sqlite3"

    Path.join(c.dir, name)
  end

  def create(c, p) do
    case scan_inventory(c) do
      {:ok, _, count} when count < 256 -> create_snapshot(c, p)
      {:ok, _, _} -> {:error, :inventory_full}
      error -> error
    end
  end

  # Bind the unpublished directory to this profile before the first write.
  # The final authenticated manifest can be absent after an interrupted VACUUM.
  def staging_path(c, p, id) do
    true = id?(id)
    tag = hmac(p.secret, ["backup-stage-v1", 0, p.profile, 0, id]) |> binary_part(0, 32)
    Path.join([c.dir, "backups", id <> "." <> tag <> ".pending"])
  end

  defp create_snapshot(c, p) do
    id = H.id()
    root = Path.join(c.dir, "backups")
    stage = staging_path(c, p, id)
    destination = Path.join(root, id)

    with :ok <- protected(c, root), :ok <- File.mkdir(stage), :ok <- protect_dir(stage) do
      result =
        try do
          db = Path.join(stage, "journal.sqlite3")

          with :ok <- protected(c, stage),
               {:ok, inputs} <- inputs(c, p),
               {:ok, release} <- release_id(c),
               {:ok, state} <- Recovery.state(p),
               :ok <- Database.backup(p.db, db),
               :ok <- protected(c, stage),
               :ok <-
                 Database.inspect_existing(
                   db,
                   p.profile,
                   p.store,
                   [p.guard],
                   p.digest,
                   p.revision
                 ),
               {:ok, summary} <- Database.inspect_summary(db),
               true <- summary == Map.take(state, [:cut, :counts, :streams]),
               %{cut: cut, counts: counts} = summary,
               {:ok, database} <- file_hash(db),
               :ok <- F.write(c, stage, "identity", inputs.identity),
               :ok <- F.write(c, stage, "backup-settings", inputs.settings),
               :ok <- F.write(c, stage, "backup-locators", inputs.locators),
               manifest = %{
                 "schema" => 1,
                 "backup" => id,
                 "profile" => p.profile,
                 "store" => p.store,
                 "guard" => p.guard,
                 "config_rev" => p.revision,
                 "config_digest" => hex(p.digest),
                 "release" => release,
                 "database" => database,
                 "cut" => cut,
                 "counts" => counts,
                 "settings" => hash(inputs.settings),
                 "locators" => hash(inputs.locators),
                 "identity" => hash(inputs.identity)
               },
               :ok <- F.write(c, stage, "backup-manifest", envelope(p.secret, manifest)),
               {:ok, _} <- verify(c, p, stage, id),
               true <- F.absent?(destination),
               :ok <- File.rename(stage, destination) do
            {:ok, %{id: id, cut: cut, counts: counts}}
          else
            _ -> {:error, :snapshot_failed}
          end
        rescue
          _ -> {:error, :snapshot_failed}
        end

      # Drop only an empty stage. Nonempty leftovers stay visible for
      # explicit review, including after a process interruption.
      if match?({:error, _}, result), do: File.rmdir(stage)
      result
    else
      _ -> {:error, :snapshot_failed}
    end
  end

  @members [
    {"journal.sqlite3", "database"},
    {"settings.json", "settings"},
    {"locators.json", "locators"},
    {"identity.key", "identity"}
  ]
  @files ["backup.json" | Enum.map(@members, &elem(&1, 0))]

  @staging_files @files ++ ~w(journal.sqlite3-journal journal.sqlite3-wal journal.sqlite3-shm
    identity.key.pending settings.json.pending locators.json.pending backup.json.pending)

  # Inventory reads names and file sizes only. Restore and retirement must
  # authenticate their own selection, including after a previous interruption.
  def inventory(c) do
    with {:ok, rows, _} <- scan_inventory(c), do: {:ok, rows}
  end

  defp scan_inventory(c) do
    root = Path.join(c.dir, "backups")

    with :ok <- protected(c, root),
         {:ok, names} when length(names) <= 256 <- File.ls(root),
         rows =
           names
           |> Enum.sort()
           |> Enum.map(&inventory_entry(root, &1))
           |> Enum.reject(&(&1 == :removed)),
         true <- Enum.all?(rows, &is_map/1),
         true <- Enum.uniq_by(rows, & &1.backup) == rows do
      {:ok, rows, length(names)}
    else
      _ -> {:error, :inventory_unavailable}
    end
  end

  defp entry_kind(<<id::binary-size(32), ".", tag::binary-size(32), ".pending">>) do
    if id?(tag), do: {id, :pending}, else: {nil, nil}
  end

  defp entry_kind(<<id::binary-size(32), ".retiring">>), do: {id, :retiring}
  defp entry_kind(id), do: {id, :stored}

  defp inventory_entry(parent, name) do
    {id, state} = entry_kind(name)
    root = Path.join(parent, name)

    with true <- id?(id),
         {:ok, %{type: :directory}} <- File.lstat(root),
         {:ok, names} <- File.ls(root) do
      snapshot_entry(root, id, state, names)
    else
      _ -> :invalid
    end
  end

  # A crash between unlinking the manifest and rmdir leaves no recoverable
  # bytes. Never remove an unreviewed directory during inventory.
  defp snapshot_entry(_, _, :retiring, []), do: :removed

  defp snapshot_entry(root, id, state, names) do
    with true <- valid_members?(state, names),
         sizes = Enum.map(names, &File.lstat(Path.join(root, &1))),
         true <- Enum.all?(sizes, &match?({:ok, %{type: :regular, links: 1}}, &1)) do
      %{backup: id, state: state, bytes: Enum.sum(for {:ok, stat} <- sizes, do: stat.size)}
    else
      _ -> :invalid
    end
  end

  defp valid_members?(:pending, names), do: names -- @staging_files == []
  defp valid_members?(:stored, names), do: Enum.sort(names) == Enum.sort(@files)
  defp valid_members?(:retiring, names), do: "backup.json" in names and names -- @files == []

  def retire_preview(c, p, id) do
    with true <- id?(id),
         {:ok, rows} <- inventory(c),
         %{} = entry <- Enum.find(rows, &(&1.backup == id)),
         root = snapshot_path(c, p, entry),
         :ok <- protected(c, root),
         {:ok, members} <- File.ls(root),
         files = Enum.sort(members),
         true <- valid_members?(entry.state, files),
         {:ok, cut, digest} <- retirement_basis(c, p, root, entry, files) do
      {:ok, Map.merge(entry, %{cut: cut, proof: {digest, files}})}
    else
      _ -> {:error, :retirement_unavailable}
    end
  end

  # The derived path authenticates the staging identity. There is no
  # committed cut. Bind review to every remaining byte, even partial writes.
  defp retirement_basis(_, _, root, %{state: :pending}, files) do
    hashes = Enum.map(files, &file_hash(Path.join(root, &1)))
    if Enum.all?(hashes, &match?({:ok, _}, &1)), do: {:ok, nil, hashes}
  end

  defp retirement_basis(c, p, root, entry, files) do
    with {:ok, manifest, digest} <- authenticated_manifest(c, p, root, entry.backup),
         true <- Enum.all?(@members, &unchanged?(&1, root, manifest, files)),
         do: {:ok, manifest["cut"], digest}
  end

  defp unchanged?({file, key}, root, manifest, files) do
    file not in files or file_hash(Path.join(root, file)) == {:ok, manifest[key]}
  end

  defp snapshot_path(c, p, %{backup: id, state: :pending}), do: staging_path(c, p, id)

  defp snapshot_path(c, _, %{backup: id, state: state}) do
    name = if state == :retiring, do: id <> ".retiring", else: id
    Path.join([c.dir, "backups", name])
  end

  def retire(c, p, %{state: :stored} = review) do
    with {:ok, ^review} <- retire_preview(c, p, review.backup),
         root = snapshot_path(c, p, review),
         pending = root <> ".retiring",
         true <- F.absent?(pending),
         :ok <- File.rename(root, pending) do
      retire(c, p, %{review | state: :retiring})
    else
      _ -> {:error, :retirement_unavailable}
    end
  end

  # Only withdrawn or never-published stages may be deleted. Preserve the
  # authenticated manifest until every reviewed payload has been removed.
  def retire(c, p, %{state: state} = review) when state in [:retiring, :pending] do
    case retire_preview(c, p, review.backup) do
      {:ok, ^review} -> remove_reviewed(snapshot_path(c, p, review), review.proof)
      _ -> {:error, :retirement_unavailable}
    end
  end

  defp remove_reviewed(root, {_, files}) do
    {manifest, payloads} = Enum.split_with(files, &(&1 == "backup.json"))
    remove = &(File.rm(Path.join(root, &1)) == :ok)

    with true <- Enum.all?(payloads, remove),
         {:ok, ^manifest} <- File.ls(root),
         true <- Enum.all?(manifest, remove),
         :ok <- File.rmdir(root) do
      {:ok, :retired}
    else
      _ -> {:error, :cleanup_required}
    end
  end

  def preview(c, p, id) do
    with true <- id?(id),
         {:ok, state} <- Recovery.state(p),
         {:ok, backup} <- verify(c, p, Path.join([c.dir, "backups", id]), id),
         true <- backup.manifest["cut"] <= state.cut,
         {:ok, losses} <- Recovery.losses(backup.streams, state.streams) do
      {:ok,
       %{
         backup: id,
         cut: backup.manifest["cut"],
         current_cut: state.cut,
         losses: losses,
         counts: backup.manifest["counts"],
         current_counts: state.counts,
         proof: proof(backup, state)
       }}
    else
      _ -> {:error, :restore_unavailable}
    end
  end

  # Only stopped maintenance owns this operation. The active store stays intact
  # until the new store has been fully reconciled, sealed and verified.
  def stage(c, p, guard, preview, floor) do
    with true <- id?(preview.backup),
         {:ok, current} <- Recovery.state(p),
         {:ok, backup} <-
           verify(c, p, Path.join([c.dir, "backups", preview.backup]), preview.backup),
         true <- proof(backup, current) == preview.proof,
         {:ok, manifest} <- read_object(c, c.dir, "manifest"),
         next = H.id(),
         path = active_path(c, manifest, next),
         true <- not File.exists?(path) do
      staging =
        Map.merge(guard, %{
          "phase" => "restore_staging",
          "pending" => %{
            "backup" => preview.backup,
            "next_store" => next,
            "cut" => current.cut
          }
        })

      # Publish operation ownership before creating any future-store files.
      # After this point even a failed copy is recovered under the lock.
      with :ok <- F.write(c, c.guard_dir, "guard", JSON.encode!(staging)),
           :ok <- copy_exclusive(backup.path, path),
           :ok <- protected(c, c.dir),
           {:ok, digest} <- file_hash(path),
           true <- digest == backup.manifest["database"],
           :ok <-
             Database.inspect_existing(
               path,
               p.profile,
               backup.manifest["store"],
               [p.guard],
               p.digest,
               p.revision
             ),
           :ok <- reconcile(path, p, backup, current, next, floor),
           :ok <- Database.seal(path),
           :ok <- protected(c, c.dir),
           :ok <-
             Database.inspect_existing(path, p.profile, next, [p.guard], p.digest, p.revision),
           {:ok, database} <- file_hash(path) do
        pending = %{
          staging
          | "phase" => "restoring",
            "pending" => Map.put(staging["pending"], "database", database)
        }

        publish_pending(c, pending)
      else
        _ -> {:error, :publication_uncertain}
      end
    else
      _ -> {:error, :stale_preview}
    end
  rescue
    _ -> {:error, :publication_uncertain}
  end

  defp publish_pending(c, pending) do
    case F.write(c, c.guard_dir, "guard", JSON.encode!(pending)) do
      :ok -> {:ok, :restart_required}
      _ -> {:error, :publication_uncertain}
    end
  rescue
    _ -> {:error, :publication_uncertain}
  end

  defp reconcile(path, p, backup, current, next, floor) do
    with {:ok, db} <- Database.open(path) do
      try do
        with {:ok, :restored} <-
               Recovery.restore(
                 %{p | db: db, store: backup.manifest["store"]},
                 current,
                 next,
                 floor
               ),
             do: Database.reset_jobs(db)
      after
        Database.close(db)
      end
    end
  end

  # Called under the profile lock, before any writable repository or source is
  # opened. A crash after removal of the old family is safe and repeatable.
  def finish_pending(
        c,
        %{"phase" => "restore_staging", "pending" => pending} = guard,
        manifest,
        selection
      ) do
    old = active_path(c, manifest, guard["store"])
    staged = active_path(c, manifest, pending["next_store"])
    # Only the protected operation's own staged family can be discarded. The
    # currently selected store must still validate before aborting staging.
    with :ok <- protected(c, c.dir),
         :ok <-
           Database.inspect_existing(
             old,
             guard["profile"],
             guard["store"],
             [guard["token"]],
             selection.digest,
             selection.revision
           ),
         :ok <- remove_family(staged),
         :ok <- only_active(c, old),
         stable = guard |> Map.delete("pending") |> Map.put("phase", "stable"),
         :ok <- F.write(c, c.guard_dir, "guard", JSON.encode!(stable)) do
      {:ok, stable}
    else
      _ -> {:error, :recovery_required}
    end
  end

  def finish_pending(
        c,
        %{"phase" => "restoring", "pending" => pending} = guard,
        manifest,
        selection
      ) do
    path = active_path(c, manifest, pending["next_store"])
    old = active_path(c, manifest, guard["store"])

    with :ok <- protected(c, c.dir),
         {:ok, digest} <- file_hash(path),
         true <- digest == pending["database"],
         :ok <-
           Database.inspect_existing(
             path,
             guard["profile"],
             pending["next_store"],
             [guard["token"]],
             selection.digest,
             selection.revision
           ),
         {:ok, %{cut: cut}} <- Database.inspect_summary(path),
         true <- cut >= pending["cut"],
         :ok <- remove_family(old),
         stable =
           guard
           |> Map.delete("pending")
           |> Map.merge(%{"phase" => "stable", "store" => pending["next_store"]}),
         :ok <- only_active(c, path),
         :ok <- F.write(c, c.guard_dir, "guard", JSON.encode!(stable)) do
      {:ok, stable}
    else
      _ -> {:error, :recovery_required}
    end
  end

  def finish_pending(c, guard, manifest, _selection) do
    with :ok <- only_active(c, active_path(c, manifest, guard["store"])), do: {:ok, guard}
  end

  defp only_active(c, path) do
    allowed = Enum.map(["", "-wal", "-shm", "-journal"], &(Path.basename(path) <> &1))

    with {:ok, entries} <- File.ls(c.dir),
         true <-
           Enum.all?(entries, fn name ->
             not ((String.starts_with?(name, "journal-") and String.contains?(name, ".sqlite3")) or
                    String.starts_with?(name, "journal.sqlite3") or
                    String.starts_with?(name, "journal.create-")) or name in allowed
           end) do
      :ok
    else
      _ -> {:error, :recovery_required}
    end
  end

  defp authenticated_manifest(c, p, root, id) do
    with {:ok, %{"manifest" => encoded, "mac" => mac} = wrapper} <-
           read_object(c, root, "backup-manifest"),
         true <- map_size(wrapper) == 2,
         {:ok, bytes} <- Base.decode64(encoded),
         true <- mac == hmac(p.secret, bytes),
         {:ok, m} when is_map(m) <- JSON.decode(bytes),
         true <-
           Enum.sort(Map.keys(m)) == Enum.sort(@keys) and m["schema"] == 1 and m["backup"] == id,
         true <- m["profile"] == p.profile do
      {:ok, m, hash(bytes)}
    else
      _ -> {:error, :invalid_backup}
    end
  rescue
    _ -> {:error, :invalid_backup}
  end

  defp verify(c, p, root, id) do
    path = Path.join(root, "journal.sqlite3")

    with :ok <- protected(c, Path.join(c.dir, "backups")),
         :ok <- protected(c, root),
         {:ok, m, digest} <- authenticated_manifest(c, p, root, id),
         true <-
           matching_backup?(m, p),
         {:ok, release} <- release_id(c),
         true <- release == m["release"],
         {:ok, inputs} <- inputs(c, p),
         {:ok, identity} <- F.read(c, root, "identity"),
         {:ok, settings} <- F.read(c, root, "backup-settings"),
         {:ok, locators} <- F.read(c, root, "backup-locators"),
         true <-
           identity == inputs.identity and settings == inputs.settings and
             locators == inputs.locators and
             hash(identity) == m["identity"] and hash(settings) == m["settings"] and
             hash(locators) == m["locators"],
         {:ok, database} <- file_hash(path),
         true <- database == m["database"],
         :ok <-
           Database.inspect_existing(path, p.profile, m["store"], [p.guard], p.digest, p.revision),
         {:ok, %{cut: cut, counts: counts, streams: streams}} <- Database.inspect_summary(path),
         true <- cut == m["cut"] and counts == m["counts"] do
      {:ok, %{manifest: m, path: path, digest: digest, streams: streams}}
    else
      _ -> {:error, :invalid_backup}
    end
  rescue
    _ -> {:error, :invalid_backup}
  end

  defp inputs(c, p) do
    with {:ok, identity} <- F.read(c, c.dir, "identity"),
         true <- identity == hex(p.secret),
         {:ok, settings} <- F.read(c, c.dir, hex(p.digest)),
         true <- hash(settings) == hex(p.digest),
         {:ok, locators} <- F.read(c, c.dir, "profile"),
         do: {:ok, %{identity: identity, settings: settings, locators: locators}}
  end

  defp read_object(c, root, name) do
    with {:ok, bytes} <- F.read(c, root, name),
         {:ok, data} when is_map(data) <- JSON.decode(bytes),
         do: {:ok, data}
  end

  defp envelope(secret, value) do
    bytes = JSON.encode!(value)
    JSON.encode!(%{"manifest" => Base.encode64(bytes), "mac" => hmac(secret, bytes)})
  end

  defp hmac(secret, bytes), do: hex(:crypto.mac(:hmac, :sha256, secret, bytes))

  defp proof(backup, current),
    do: hash(:erlang.term_to_binary({backup.digest, current}, [:deterministic]))

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
  defp hash(bytes), do: hex(:crypto.hash(:sha256, bytes))
  defp id?(s), do: is_binary(s) and Regex.match?(~r/\A[0-9a-f]{32}\z/, s)

  # Bind backups to the actual loaded paired code, not just a display version.
  # Signed installation attestation is a separate release qualification.
  defp release_id(c) do
    modules =
      Enum.flat_map([:jarvis, :nook_desktop], fn app -> Application.spec(app, :modules) || [] end)

    hashes =
      for module <- Enum.sort(modules) do
        {^module, bytes, _} = :code.get_object_code(module)
        {module, hash(bytes)}
      end

    true = hashes != []
    helper = if c.helper, do: file_hash(c.helper), else: {:ok, "fixture"}

    with {:ok, native} <- helper,
         do: {:ok, hash(:erlang.term_to_binary({hashes, native}, [:deterministic]))}
  rescue
    _ -> {:error, :release_unavailable}
  end

  defp file_hash(path) do
    with {:ok, %{type: :regular, links: 1} = before} <- File.lstat(path) do
      value =
        path
        |> File.stream!(1_048_576, [])
        |> Enum.reduce(:crypto.hash_init(:sha256), fn bytes, ctx ->
          :crypto.hash_update(ctx, bytes)
        end)
        |> :crypto.hash_final()
        |> hex()

      with {:ok, after_read} <- File.lstat(path),
           true <- Map.drop(before, [:atime]) == Map.drop(after_read, [:atime]),
           do: {:ok, value}
    end
  rescue
    _ -> {:error, :file_unavailable}
  end

  defp copy_exclusive(source, destination) do
    with {:ok, out} <- File.open(destination, [:write, :exclusive, :binary]) do
      result =
        try do
          with :ok <- Database.protect(destination) do
            Enum.each(File.stream!(source, 1_048_576, []), fn bytes ->
              :ok = IO.binwrite(out, bytes)
            end)

            :file.sync(out)
          end
        rescue
          _ -> {:error, :copy_failed}
        after
          File.close(out)
        end

      if result != :ok, do: File.rm(destination)
      result
    end
  end

  defp remove_family(path) do
    Enum.reduce_while(["-shm", "-wal", "-journal", ""], :ok, fn suffix, :ok ->
      case File.lstat(path <> suffix) do
        {:error, :enoent} ->
          {:cont, :ok}

        {:ok, %{type: :regular, links: 1}} ->
          delete_file(path, suffix)

        _ ->
          {:halt, {:error, :cleanup_required}}
      end
    end)
  end

  defp protect_dir(path),
    do: if(match?({:win32, _}, :os.type()), do: :ok, else: File.chmod(path, 0o700))

  defp protected(c, root) do
    if match?({:win32, _}, :os.type()) do
      case H.Process.run(c.helper, ["--jarvis-profile-check", root], timeout: 3_000) do
        {:ok, "OK"} -> :ok
        _ -> {:error, :unsafe_directory}
      end
    else
      import Bitwise, only: [band: 2]

      with {:ok, %{type: :directory, mode: mode}} <- File.lstat(root),
           true <- band(mode, 0o077) == 0 do
        :ok
      else
        _ -> {:error, :unsafe_directory}
      end
    end
  end

  defp matching_backup?(m, p) do
    m["profile"] == p.profile and m["guard"] == p.guard and id?(m["store"]) and
      m["config_rev"] == p.revision and m["config_digest"] == hex(p.digest)
  end

  defp delete_file(path, suffix) do
    if File.rm(path <> suffix) == :ok,
      do: {:cont, :ok},
      else: {:halt, {:error, :cleanup_required}}
  end
end
