defmodule NookDesktop.JarvisHost.JournalProfile do
  @moduledoc "Current-format creation and validation under the exclusive profile lock."
  alias Jarvis.Contracts.ProfileLimits
  alias Jarvis.Journal.{Budget, Database}
  alias NookDesktop.JarvisHost, as: H
  alias H.PrivateFiles, as: F
  @format 1
  # The guest opt-in and maintenance fence are provisioned before first startup.
  # They are current-format control files, not Journal identity or evidence.
  @initial_files ~w(profile.json profile.lock wire.key hindsight.key settings delivery imports jobs backups guest-collection.json guest-collection.paused guest-collection.epoch)

  def configured(config, settings) do
    key = {"desktop", "native", "measured"}

    descriptor =
      descriptor(
        key,
        "desktop",
        "desktop",
        "desktop.measured",
        ~w(capture retain owner_display extract)
      )

    spec = %{
      scope: "desktop",
      locator: "desktop",
      representation: "desktop.measured",
      wire: 65_536,
      decoded: 131_072,
      items: 32
    }

    {descriptors, grants, sources} =
      H.ApprovedExport.enrollment(config, Map.get(settings, "exports", []))

    {editor_descriptors, editor_grants, editor_sources} =
      H.EditorSource.enrollment(config, Map.get(settings, "editors", []))

    true =
      MapSet.disjoint?(
        MapSet.new(Map.keys(grants), &elem(&1, 1)),
        MapSet.new(Map.keys(editor_grants), &elem(&1, 1))
      )

    {continuous_descriptors, continuous_grants, continuous_sources} =
      H.ContinuousSources.enrollment(config, Map.get(settings, "continuous_sources", []))

    true =
      MapSet.disjoint?(
        MapSet.new(Map.keys(continuous_grants)),
        MapSet.new(Map.keys(grants) ++ Map.keys(editor_grants))
      )

    descriptors = descriptors ++ editor_descriptors ++ continuous_descriptors
    grants = grants |> Map.merge(editor_grants) |> Map.merge(continuous_grants)
    sources = sources |> Map.merge(editor_sources) |> Map.merge(continuous_sources)

    grants =
      Map.put(grants, key, %{capture: spec, retain: true, owner_display: true, extract: true})

    live = {"desktop", "native", "live"}

    activity = %{
      capture: %{
        scope: "desktop",
        locator: :foreground,
        representation: "activity.events",
        wire: 1024,
        decoded: 4096,
        items: 1
      },
      live_apply: true,
      owner_display: true
    }

    {descriptors, grants} =
      source_purposes(
        [descriptor | descriptors],
        Map.put(grants, live, activity),
        Map.get(settings, "source_purposes", [])
      )

    {grants, route} = context_route(config, grants, settings["context_model_digest"])
    memory = memory_route(config, settings["hindsight"])
    retain = Map.get(settings, "retain_desktop_activity", false)
    true = is_boolean(retain)

    sources =
      sources
      |> Map.put(key, %{adapter: H.NativeSource, retain_activity: retain})
      |> Map.put(live, %{adapter: H.NativeSource})

    Map.merge(config, %{
      memory: memory,
      context_route: route,
      journal_format: @format,
      guard_dir: config.dir <> ".guard",
      descriptors: descriptors,
      live_grants: grants,
      sources: sources
    })
  end

  # The protected settings select purpose grants independently of service routes.
  # An enrolled service never adds permission to any source descriptor.
  def source_purposes(descriptors, grants, selections)
      when is_list(selections) and length(selections) <= 48 do
    selected =
      Enum.reduce(selections, %{}, fn
        %{"stream" => [scope, source, stream], "purposes" => purposes} = entry, acc ->
          key = {scope, source, stream}
          true = map_size(entry) == 2 and Map.has_key?(grants, key) and not Map.has_key?(acc, key)

          allowed = allowed_purposes(key, grants[key])

          true =
            is_list(purposes) and Enum.uniq(purposes) == purposes and
              Enum.all?(purposes, &(&1 in allowed))

          # Local evidence search requires both indexing and owner answer access.
          selected = if "answer" in purposes, do: ["index" | purposes], else: purposes
          Map.put(acc, key, selected)
      end)

    ds =
      Enum.map(descriptors, fn d ->
        added =
          Enum.map(
            Map.get(selected, d.stream, []),
            &%{"purpose" => &1, "locator" => d.locator, "representation" => d.representation}
          )

        %{d | rules: JSON.encode!(JSON.decode!(d.rules) ++ added)}
      end)

    gs =
      Map.new(grants, fn {key, grant} ->
        purposes = Map.get(selected, key, [])

        {key,
         grant
         |> Map.put_new(:answer, "answer" in purposes)
         |> Map.put(:interpret_granted, "interpret" in purposes)
         |> Map.put(:project, "project" in purposes)
         |> Map.put(:saved_read, "saved_read" in purposes)}
      end)

    {ds, gs}
  end

  defp allowed_purposes(_, %{live_apply: true}), do: ["interpret"]

  defp allowed_purposes({"desktop", "native", "measured"}, _),
    do: ~w(interpret project saved_read answer)

  defp allowed_purposes(_, %{capture: %{representation: r}})
       when r in ~w(desktop.content desktop.visual workspace.events audio.chunks),
       do: ~w(interpret project saved_read answer)

  defp allowed_purposes(_, %{capture: %{representation: rep}}),
    do:
      if(Jarvis.Core.Workstation.representation?(rep),
        do: ~w(interpret project saved_read answer),
        else: ~w(interpret project saved_read)
      )

  defp allowed_purposes(_, _), do: ~w(interpret project saved_read)

  defp memory_route(_config, nil), do: nil

  defp memory_route(config, %{"image" => image, "openapi" => openapi} = selected) do
    true = map_size(selected) == 2 and digest?(image) and digest?(openapi)

    %{
      image: image,
      openapi: openapi,
      fingerprint: hash(image <> openapi),
      dir: config.dir,
      helper: config.helper,
      adapter: H.Hindsight
    }
  end

  defp context_route(_config, grants, nil), do: {grants, nil}

  defp context_route(config, grants, digest) do
    true = digest?(digest)
    [route] = H.routes(config)
    true = route.structured?
    route = %{route | model_digest: digest}

    gs =
      Map.new(grants, fn {key, grant} ->
        value =
          if grant.interpret_granted,
            do:
              Map.put(grant, :interpret, %{
                route: route,
                model: route.client.model,
                destination: route.destination
              }),
            else: grant

        {key, value}
      end)

    {gs, route}
  end

  def descriptor(key, adapter, locator, representation, purposes) do
    rules =
      Enum.map(
        purposes,
        &%{"purpose" => &1, "locator" => locator, "representation" => representation}
      )

    %{
      stream: key,
      adapter: adapter,
      locator: locator,
      representation: representation,
      rules: JSON.encode!(rules),
      scope_epoch: 1,
      policy_rev: 1
    }
  end

  def open(config) do
    guard_path = Path.join(config.guard_dir, "guard.json")
    manifest_path = Path.join(config.dir, "journal-profile.json")
    db_path = Path.join(config.dir, "journal.sqlite3")

    if F.absent?(guard_path) and F.absent?(manifest_path) and F.absent?(db_path) and
         F.absent?(Path.join(config.dir, "identity.key")) do
      create(config, db_path)
    else
      case object(config, config.guard_dir, "guard") do
        {:ok, %{"phase" => "creating"} = guard} -> resume_creation(config, db_path, guard)
        _ -> reopen(config, db_path)
      end
    end
  rescue
    _ -> {:error, :recovery_required}
  end

  defp create(c, db_path) do
    ids = %{
      "format" => @format,
      "profile" => H.id(),
      "store" => H.id(),
      "token" => H.id(),
      "create_id" => H.id()
    }

    digest = hash(JSON.encode!(settings(c, ids["profile"])))

    guard =
      Map.merge(ids, %{
        "phase" => "creating",
        "floor_us" => 0,
        "pending" => %{"snapshot" => digest, "identity" => nil}
      })

    with true <- fresh?(c), :ok <- F.write(c, c.guard_dir, "guard", JSON.encode!(guard)) do
      resume_creation(c, db_path, guard)
    else
      _ -> {:error, :recovery_required}
    end
  end

  # The protected intent owns exactly this stage, snapshot and initial
  # profile/store identity before any of them are created. A published
  # database is never replaced by a resumed creation.
  defp resume_creation(c, db_path, %{"pending" => pending} = guard) when is_map(pending) do
    with true <-
           map_size(guard) == 8 and map_size(pending) == 2 and guard["format"] == @format and
             guard["floor_us"] == 0,
         true <- Enum.all?(~w(profile store token create_id), &id?(guard[&1])),
         true <-
           digest?(pending["snapshot"]) and
             (is_nil(pending["identity"]) or digest?(pending["identity"])),
         bytes = JSON.encode!(settings(c, guard["profile"])),
         true <- hash(bytes) == pending["snapshot"],
         stage = Path.join(c.dir, "journal.create-" <> guard["create_id"] <> ".sqlite3"),
         true <- creation_names?(c, db_path, stage, pending["snapshot"]),
         {:ok, identity, guard} <- creation_identity(c, guard, db_path, stage),
         manifest =
           Map.merge(
             Map.take(guard, ~w(format profile store token create_id)),
             %{"snapshot" => pending["snapshot"], "identity" => hash(identity)}
           ),
         :ok <- write_once(c, pending["snapshot"], bytes),
         :ok <- creation_database(c, db_path, stage, manifest, identity),
         :ok <- write_once(c, "manifest", JSON.encode!(manifest)) do
      reopen(c, db_path)
    else
      _ -> {:error, :recovery_required}
    end
  end

  defp resume_creation(_, _, _), do: {:error, :recovery_required}

  defp creation_names?(c, active, stage, digest) do
    allowed =
      for path <- [active, stage],
          suffix <- ["", "-wal", "-shm", "-journal"],
          do: Path.basename(path) <> suffix

    with {:ok, entries} <- File.ls(c.dir),
         {:ok, settings} <- File.ls(Path.join(c.dir, "settings")) do
      Enum.all?(entries, fn name ->
        name in (allowed ++
                   @initial_files ++ ~w(identity.key journal-profile.json))
      end) and
        Enum.all?(settings, &(&1 == digest <> ".json")) and valid_import_names?(c)
    else
      _ -> false
    end
  end

  defp creation_identity(c, guard, active, stage) do
    case F.read(c, c.dir, "identity") do
      {:ok, identity} ->
        if digest?(identity) and hash(identity) == guard["pending"]["identity"],
          do: {:ok, identity, guard},
          else: {:error, :recovery_required}

      _ ->
        # A key whose bytes were never published can be regenerated only
        # before any dependent file exists. A missing established key is not
        # a recoverable creation interruption.
        {:ok, path} = F.path(c.dir, "identity")
        {:ok, snapshot} = F.path(c.dir, guard["pending"]["snapshot"])
        {:ok, manifest} = F.path(c.dir, "manifest")

        if Enum.all?(
             [path, snapshot, manifest, active, stage] ++
               Enum.map(["-wal", "-shm", "-journal"], &(stage <> &1)),
             &F.absent?/1
           ) do
          identity = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
          guard = put_in(guard["pending"]["identity"], hash(identity))

          persist_identity(c, guard, identity)
        else
          {:error, :recovery_required}
        end
    end
  end

  defp write_once(c, selector, bytes) do
    with {:ok, path} <- F.path(c.dir, selector) do
      if F.absent?(path),
        do: F.write(c, c.dir, selector, bytes),
        else: verify_existing(c, selector, bytes)
    end
  end

  defp creation_database(c, active, stage, manifest, identity) do
    p = parameters(c, nil, manifest, identity)

    inspect = fn path ->
      with :ok <-
             Database.inspect_existing(path, p.profile, p.store, [p.guard], p.digest, p.revision),
           {:ok, %{cut: 0, counts: []}} <- Database.inspect_summary(path) do
        :ok
      else
        _ -> {:error, :recovery_required}
      end
    end

    if F.absent?(active) do
      # An incomplete operation-owned stage may be recreated. An unexpected
      # file type or an already published manifest blocks recovery instead.
      {:ok, manifest_path} = F.path(c.dir, "manifest")

      with true <- F.absent?(manifest_path),
           :ok <- ensure_creation_stage(stage, p, inspect),
           :ok <- Database.seal(stage),
           :ok <- inspect.(stage),
           true <- F.absent?(active),
           do: File.rename(stage, active)
    else
      with true <- Enum.all?(["", "-wal", "-shm", "-journal"], &F.absent?(stage <> &1)),
           do: inspect.(active)
    end
  end

  defp ensure_creation_stage(stage, p, inspect) do
    if inspect.(stage) == :ok do
      :ok
    else
      result =
        Enum.reduce_while(["-shm", "-wal", "-journal", ""], :ok, fn suffix, :ok ->
          remove_stage_file(stage, suffix)
        end)

      with :ok <- result, do: Database.create(stage, p)
    end
  end

  defp fresh?(c) do
    with {:ok, entries} <- File.ls(c.dir), {:ok, []} <- File.ls(c.guard_dir) do
      Enum.all?(entries, &(&1 in @initial_files)) and
        Enum.all?(~w(settings jobs), fn name ->
          File.ls(Path.join(c.dir, name)) == {:ok, []}
        end) and valid_import_names?(c)
    else
      _ -> false
    end
  end

  defp valid_import_names?(c) do
    allowed = for {_key, %{adapter: H.ApprovedExport, id: id}} <- c.sources, do: id <> ".json"

    case File.ls(Path.join(c.dir, "imports")) do
      {:ok, names} -> Enum.all?(names, &(&1 in allowed))
      _ -> false
    end
  end

  defp reopen(c, _db_path) do
    with {:ok, guard} <- object(c, c.guard_dir, "guard"),
         {:ok, manifest} <- object(c, c.dir, "manifest"),
         true <- matching?(guard, manifest),
         {:ok, identity} <- F.read(c, c.dir, "identity"),
         true <- hash(identity) == manifest["identity"] and byte_size(identity) == 64,
         store = selected_store(guard),
         db_path = H.Backup.active_path(c, manifest, store),
         {:ok, selection} <-
           Database.inspect_selection(db_path, manifest["profile"], store, tokens(guard)),
         :ok <- verify_initial(guard, manifest, selection),
         {:ok, limits} <- load_limits(c, manifest["profile"], selection.digest),
         {:ok, guard} <- H.Backup.finish_pending(c, guard, manifest, selection),
         true <- guard["store"] == store,
         expected = parameters(c, nil, Map.put(manifest, "store", store), identity),
         {:ok, db} <- Database.open(db_path) do
      p = %{
        expected
        | db: db,
          guard: guard["token"],
          revision: selection.revision,
          digest: selection.digest,
          limits: limits
      }

      result =
        with {:ok, p} <- recover_guard(c, p, guard),
             {:ok, ^selection} <- Jarvis.Journal.selection(p) do
          {:ok, p}
        end

      case result do
        {:ok, _} ->
          result

        _ ->
          Database.close(db)
          {:error, :recovery_required}
      end
    else
      _ -> {:error, :recovery_required}
    end
  end

  defp selected_store(%{"phase" => "restoring", "pending" => pending}), do: pending["next_store"]
  defp selected_store(guard), do: guard["store"]

  defp tokens(%{"phase" => "restricting"} = guard),
    do: [guard["token"], guard["pending"]["next_token"]]

  defp tokens(guard), do: [guard["token"]]

  defp verify_initial(_guard, manifest, %{revision: 1, digest: digest}) do
    if Base.encode16(digest, case: :lower) == manifest["snapshot"], do: :ok, else: :error
  end

  defp verify_initial(%{"phase" => "creating"}, _, _), do: :error
  defp verify_initial(_, _, _), do: :ok

  defp load_limits(c, profile, digest) do
    name = Base.encode16(digest, case: :lower)

    with {:ok, bytes} <- F.read(c, c.dir, name),
         true <- hash(bytes) == name,
         {:ok, %{"limits" => limits} = snapshot} <- JSON.decode(bytes),
         true <-
           ProfileLimits.valid?(limits) and
             snapshot == settings(c, profile, limits),
         do: {:ok, limits}
  end

  def activate_limits(c, p, operation, limits) do
    with true <- id?(operation) and ProfileLimits.valid?(limits),
         :ok <- Budget.verify_reserve(%{p | limits: limits}),
         {:ok, %{metadata_bytes: used}} <- Budget.status(p),
         true <- used < limits["metadata_bytes"],
         bytes = JSON.encode!(settings(c, p.profile, limits)),
         name = hash(bytes),
         :ok <- write_once(c, name, bytes),
         :ok <- verify_existing(c, name, bytes) do
      owner = :crypto.mac(:hmac, :sha256, p.secret, ["profile-settings", p.profile])

      Jarvis.Journal.activate(
        p,
        operation,
        owner,
        Base.decode16!(name, case: :lower),
        System.system_time(:microsecond)
      )
    else
      false -> {:error, :invalid_settings}
      error -> error
    end
  end

  defp recover_guard(c, p, %{"phase" => "creating"} = guard) do
    with {:ok, %{revision: 1, digest: digest}} <- Jarvis.Journal.selection(p),
         true <- digest == p.digest,
         :ok <-
           F.write(
             c,
             c.guard_dir,
             "guard",
             JSON.encode!(guard |> Map.delete("pending") |> Map.put("phase", "stable"))
           ),
         do: {:ok, p}
  end

  defp recover_guard(_, p, %{"phase" => "stable"}), do: {:ok, p}

  defp recover_guard(c, p, %{"phase" => "restricting", "pending" => pending} = guard),
    do: finish_restriction(c, p, guard, pending)

  def finish_restriction(c, p, guard, pending) do
    next = %{p | guard: pending["next_token"]}

    result =
      case Jarvis.Journal.selection(p) do
        {:ok, %{revision: revision, digest: digest}}
        when revision == p.revision and digest == p.digest ->
          Jarvis.Journal.Restriction.commit(p, pending, System.system_time(:microsecond))

        _ ->
          if Jarvis.Journal.Restriction.committed?(next, pending),
            do: {:ok, :replayed},
            else: {:error, :recovery_required}
      end

    with {:ok, _} <- result,
         {:ok, %{revision: revision, digest: digest}} <- Jarvis.Journal.selection(next),
         true <-
           revision == p.revision and digest == p.digest and
             Jarvis.Journal.Restriction.committed?(next, pending),
         stable =
           guard
           |> Map.delete("pending")
           |> Map.merge(%{"phase" => "stable", "token" => next.guard}),
         :ok <- F.write(c, c.guard_dir, "guard", JSON.encode!(stable)),
         do: {:ok, next}
  end

  defp matching?(guard, manifest) do
    keys = ~w(format profile create_id)

    valid_manifest?(manifest, guard) and
      id?(manifest["store"]) and
      Map.take(guard, keys) == Map.take(manifest, keys) and
      Enum.all?(~w(snapshot identity), &digest?(manifest[&1])) and valid_phase?(guard, manifest)
  end

  defp valid_phase?(%{"phase" => "creating", "pending" => pending} = g, m),
    do:
      map_size(g) == 8 and is_map(pending) and map_size(pending) == 2 and g["token"] == m["token"] and
        g["store"] == m["store"] and pending["snapshot"] == m["snapshot"] and
        pending["identity"] == m["identity"]

  defp valid_phase?(%{"phase" => "stable"} = g, _), do: map_size(g) == 7

  defp valid_phase?(%{"phase" => "restricting", "pending" => p} = g, _) when is_map(p),
    do:
      map_size(g) == 8 and map_size(p) == 5 and p["scope"] == "desktop" and
        Enum.all?(~w(original operation next_token), &id?(p[&1])) and digest?(p["digest"]) and
        p["next_token"] != g["token"]

  defp valid_phase?(%{"phase" => "restore_staging", "pending" => p} = g, _) when is_map(p),
    do:
      map_size(g) == 8 and map_size(p) == 3 and id?(p["backup"]) and id?(p["next_store"]) and
        p["next_store"] != g["store"] and is_integer(p["cut"]) and p["cut"] >= 0

  defp valid_phase?(%{"phase" => "restoring", "pending" => p} = g, _) when is_map(p),
    do:
      map_size(g) == 8 and map_size(p) == 4 and id?(p["backup"]) and id?(p["next_store"]) and
        p["next_store"] != g["store"] and digest?(p["database"]) and is_integer(p["cut"]) and
        p["cut"] >= 0

  defp valid_phase?(_, _), do: false

  defp settings(c, profile, limits \\ ProfileLimits.defaults()),
    do: %{
      "schema_version" => 1,
      "limits" => limits,
      "profile_id" => profile,
      "hindsight" =>
        if(c.memory,
          do:
            Map.take(c.memory, [:image, :openapi, :fingerprint])
            |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
        ),
      "retain_desktop_activity" => c.sources[{"desktop", "native", "measured"}].retain_activity,
      "live_interpret" => c.live_grants[{"desktop", "native", "live"}].interpret_granted,
      "context_route" => if(c.context_route, do: Jarvis.Cognition.Route.public(c.context_route)),
      "streams" =>
        Enum.map(c.descriptors, fn d ->
          %{
            "stream" => Tuple.to_list(d.stream),
            "adapter" => d.adapter,
            "locator" => d.locator,
            "representation" => d.representation,
            "rules" => JSON.decode!(d.rules)
          }
        end),
      "exports" =>
        for(
          {_key, %{adapter: H.ApprovedExport, id: id, digest: digest}} <- Enum.sort(c.sources),
          do: %{"id" => id, "digest" => digest}
        ),
      "continuous_sources" =>
        for(
          {_key, %{adapter: H.ContinuousSource, selection: selection}} <- Enum.sort(c.sources),
          do: selection
        ),
      "editors" =>
        for(
          {_key, %{adapter: H.EditorSource, id: id, uri: uri}} <- Enum.sort(c.sources),
          do: %{"id" => id, "uri" => uri}
        )
    }

  defp parameters(c, db, m, identity) do
    [first | rest] = c.descriptors

    Map.merge(first, %{
      db: db,
      profile: m["profile"],
      store: m["store"],
      guard: m["token"],
      revision: 1,
      limits: ProfileLimits.defaults(),
      digest: Base.decode16!(m["snapshot"], case: :lower),
      secret: Base.decode16!(identity, case: :lower),
      additional_streams: rest
    })
  end

  defp object(c, root, selector) do
    with {:ok, bytes} <- F.read(c, root, selector),
         {:ok, value} when is_map(value) <- JSON.decode(bytes),
         do: {:ok, value}
  end

  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp id?(s), do: is_binary(s) and Regex.match?(~r/\A[0-9a-f]{32}\z/, s)
  defp digest?(s), do: is_binary(s) and Regex.match?(~r/\A[0-9a-f]{64}\z/, s)

  defp persist_identity(c, guard, identity) do
    with :ok <- F.write(c, c.guard_dir, "guard", JSON.encode!(guard)),
         :ok <- F.write(c, c.dir, "identity", identity),
         do: {:ok, identity, guard}
  end

  defp verify_existing(c, selector, bytes) do
    if(F.read(c, c.dir, selector) == {:ok, bytes},
      do: :ok,
      else: {:error, :recovery_required}
    )
  end

  defp remove_stage_file(stage, suffix) do
    case File.lstat(stage <> suffix) do
      {:error, :enoent} ->
        {:cont, :ok}

      {:ok, %{type: :regular, links: 1}} ->
        if File.rm(stage <> suffix) == :ok,
          do: {:cont, :ok},
          else: {:halt, {:error, :recovery_required}}

      _ ->
        {:halt, {:error, :recovery_required}}
    end
  end

  defp valid_manifest?(manifest, guard) do
    map_size(manifest) == 7 and guard["format"] == @format and
      is_integer(guard["floor_us"]) and guard["floor_us"] >= 0 and
      Enum.all?(~w(profile store token create_id), &id?(guard[&1])) and id?(manifest["token"])
  end
end
