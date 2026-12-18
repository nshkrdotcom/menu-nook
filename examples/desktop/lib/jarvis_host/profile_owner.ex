defmodule NookDesktop.JarvisHost.ProfileOwner do
  @moduledoc "Hold the profile lock, supervise gate lifetime and serialize stopped-profile maintenance."
  use GenServer

  @impl true
  defdelegate format_status(status), to: Jarvis.Diagnostics, as: :redact_status
  alias NookDesktop.JarvisHost, as: H

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def bind, do: GenServer.call(__MODULE__, :bind)
  def current_format?, do: GenServer.call(__MODULE__, :current_format)
  def instance, do: GenServer.call(__MODULE__, :instance)
  def clock(deadline), do: GenServer.call(__MODULE__, {:clock, deadline})

  def forget_preview(original),
    do: GenServer.call(__MODULE__, {:forget_preview, original}, 10_000)

  def forget_confirm(id), do: GenServer.call(__MODULE__, {:forget_confirm, id}, 240_000)
  def backup_create, do: GenServer.call(__MODULE__, :backup_create, 240_000)
  def restore_preview(id), do: GenServer.call(__MODULE__, {:restore_preview, id}, 240_000)
  def restore_confirm(id), do: GenServer.call(__MODULE__, {:restore_confirm, id}, 240_000)

  @impl true
  def init(config) do
    Process.flag(:sensitive, true)
    # Finish queue shutdown before the Repo and its exclusive lock go away.
    Process.flag(:trap_exit, true)

    lock =
      if Map.get(config, :journal_format) do
        {:ok, lock} = H.ProfileLock.open(config)
        lock
      end

    journal =
      case Map.get(config, :journal_format) do
        1 ->
          {:ok, opened} = H.JournalProfile.open(config)
          owner = self()

          opened
          |> Map.put(:expiry_clock, &__MODULE__.clock/1)
          |> Map.put(:available_bytes, fn -> GenServer.call(owner, :available_bytes, 2_000) end)

        nil ->
          fixture_journal(config)
      end

    cap = :crypto.strong_rand_bytes(32)

    {:ok, gate} =
      Jarvis.start_link(%{
        owner: self(),
        capability: cap,
        grants: Map.get(config, :live_grants, %{}),
        journal: journal,
        memory: Map.get(config, :memory)
      })

    Process.monitor(gate)

    {:ok,
     %{
       cap: cap,
       gate: gate,
       controller: nil,
       lock: lock,
       journal: journal,
       config: config,
       clock: initial_clock(journal),
       clock_high: 0,
       clock_preview: nil,
       maintenance: nil
     }}
  end

  # Use the local Windows clock for ordinary startup. The protected floor
  # still prevents an earlier reading from resurrecting expired material.
  defp initial_clock(%{limits: limits}) do
    %{utc: wall(), mono: mono(), tolerance: limits["clock_jump_tolerance_us"]}
  end

  defp initial_clock(_), do: nil

  defp fixture_journal(config) do
    case Map.get(config, :journal) do
      nil ->
        nil

      value ->
        {:ok, selected} = H.SettingsSnapshot.selected(config, value)
        selected
    end
  end

  @impl true
  def handle_call(:current_format, _, s), do: {:reply, Map.get(s.config, :journal_format) == 1, s}
  def handle_call(:instance, _, s), do: {:reply, s.gate, s}

  def handle_call(:bind, {pid, _}, s) do
    cond do
      pid != Process.whereis(H.Collection) ->
        {:reply, {:error, :denied}, s}

      s.controller == pid ->
        {:reply, {:ok, s.gate}, s}

      is_nil(s.cap) ->
        {:reply, :retry, s}

      true ->
        # A sibling may have stopped between name lookup and registration.
        # Leave the capability unspent until the gate confirms all principals.
        case Jarvis.register_host(
               s.gate,
               s.cap,
               Process.whereis(H.Session),
               Process.whereis(H.SourceManager),
               pid
             ) do
          :ok -> {:reply, {:ok, s.gate}, %{s | cap: nil, controller: pid}}
          {:error, :denied} -> {:reply, :retry, s}
        end
    end
  end

  def handle_call(:available_bytes, _, %{lock: lock} = s) when not is_nil(lock) do
    case H.ProfileLock.available(lock, s.config) do
      {:ok, _} = available -> {:reply, available, s}
      error -> {:stop, :profile_probe_failed, error, s}
    end
  end

  def handle_call(:clock_preview, {pid, _} = from, s) do
    s = %{s | clock_preview: nil}

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :clock_preview, fn -> preview_clock(s) end)
    else
      _ -> {:reply, {:error, :clock_unavailable}, s}
    end
  end

  def handle_call({:clock_confirm, id}, {pid, _} = from, s) do
    preview = s.clock_preview
    s = %{s | clock_preview: nil}

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         %{id: ^id} <- preview,
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :clock_confirm, fn -> confirm_clock(s, preview) end)
    else
      _ -> {:reply, {:error, :clock_uncertain}, s}
    end
  end

  def handle_call({:forget_preview, original}, {pid, _} = from, s) do
    s = Map.delete(s, :forget)

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         true <- is_binary(original) and Regex.match?(~r/\A[0-9a-f]{32}\z/, original),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :forget_preview, fn ->
        Jarvis.Journal.Restriction.preview(s.journal, "desktop", original)
      end)
    else
      _ -> {:reply, {:error, :maintenance_unavailable}, s}
    end
  end

  def handle_call({:forget_confirm, id}, {pid, _} = from, s) do
    preview = Map.get(s, :forget)
    s = Map.delete(s, :forget)

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         %{id: ^id, expires: expires} <- preview,
         true <- mono() < expires,
         {:ok, guard} <- read_guard(s),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :forget_confirm, fn ->
        confirm_restriction(s, preview, guard)
      end)
    else
      _ -> {:reply, {:error, :maintenance_unavailable}, s}
    end
  end

  def handle_call(:limits_review, {pid, _} = from, s) do
    s = Map.delete(s, :limits_review)

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         {:ok, _} <- read_guard(s),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :limits_review, fn -> H.ProfileStorage.review(s.config, s.journal) end)
    else
      _ -> {:reply, {:error, :maintenance_unavailable}, s}
    end
  end

  def handle_call({:limits_confirm, id, limits}, {pid, _} = from, s) do
    {review, s} = Map.pop(s, :limits_review)

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         %{id: ^id, revision: revision, expires: expires} <- review,
         true <- mono() < expires and revision == s.journal.revision,
         true <- limits != s.journal.limits and Jarvis.Contracts.ProfileLimits.valid?(limits),
         {:ok, _} <- read_guard(s),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :limits_confirm, fn -> apply_limits(s, id, limits) end)
    else
      _ -> {:reply, {:error, :stale_or_invalid_settings}, s}
    end
  end

  def handle_call(action, from, s) when action in [:backups, :backup_create] do
    backup_maintenance(s, from, action, fn -> backup_operation(action, s) end)
  end

  def handle_call({:retire_preview, backup}, from, s) do
    backup_maintenance(Map.delete(s, :retirement), from, :retire_preview, fn ->
      H.Backup.retire_preview(s.config, s.journal, backup)
    end)
  end

  def handle_call({:retire_confirm, id}, from, s) do
    {review, s} = Map.pop(s, :retirement)

    with %{id: ^id, expires: expires, selection: selection} <- review,
         true <- mono() < expires do
      backup_maintenance(Map.delete(s, :restore), from, :retire_confirm, fn ->
        H.Backup.retire(s.config, s.journal, selection)
      end)
    else
      _ -> {:reply, {:error, :maintenance_unavailable}, s}
    end
  end

  def handle_call({:restore_preview, backup}, from, s) do
    backup_maintenance(Map.delete(s, :restore), from, :restore_preview, fn ->
      H.Backup.preview(s.config, s.journal, backup)
    end)
  end

  def handle_call({:restore_confirm, id}, {pid, _} = from, s) do
    preview = Map.get(s, :restore)
    s = Map.delete(s, :restore)

    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         %{id: ^id, expires: expires} <- preview,
         true <- mono() < expires,
         {:ok, guard} <- read_guard(s),
         {:ok, floor} <-
           H.ExpiryClock.effective(s.clock, guard["floor_us"], s.clock_high, wall(), mono()),
         :ok <- persist_floor(s, guard, floor),
         {:ok, guard} <- read_guard(s),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, :restore_confirm, fn ->
        stage_restore(s, guard, preview, floor)
      end)
    else
      {:error, :clock_uncertain} -> {:reply, {:error, :clock_uncertain}, %{s | clock: nil}}
      _ -> {:reply, {:error, :maintenance_unavailable}, s}
    end
  end

  def handle_call({:clock, _}, _, %{maintenance: job} = s) when not is_nil(job),
    do: {:reply, {:error, :clock_uncertain}, s}

  def handle_call({:clock, deadline}, _, s) when is_integer(deadline) do
    with {:ok, guard} <- read_guard(s),
         {:ok, cut} <-
           H.ExpiryClock.effective(s.clock, guard["floor_us"], s.clock_high, wall(), mono()),
         :ok <- if(cut >= deadline, do: persist_floor(s, guard, cut), else: :ok) do
      {:reply, {:ok, cut}, %{s | clock_high: cut}}
    else
      _ -> {:reply, {:error, :clock_uncertain}, %{s | clock: nil}}
    end
  end

  defp backup_operation(:backups, s), do: H.Backup.inventory(s.config)
  defp backup_operation(:backup_create, s), do: H.Backup.create(s.config, s.journal)

  defp backup_maintenance(s, {pid, _} = from, action, run) do
    with true <- pid == Process.whereis(H.Session) and clock_closed?(s),
         {:ok, _guard} <- read_guard(s),
         :ok <- Jarvis.maintenance_enter(s.gate) do
      maintenance(s, from, action, run)
    else
      _ -> {:reply, {:error, :maintenance_unavailable}, s}
    end
  end

  defp preview_clock(s) do
    with {:ok, guard} <- read_guard(s),
         preview = H.ExpiryClock.preview(guard["floor_us"], wall(), mono()),
         {:ok, review} <- Jarvis.Journal.Retention.preview(s.journal, preview.candidate) do
      {:ok, Map.merge(preview, review)}
    end
  end

  defp confirm_clock(s, %{digest: expected} = preview) do
    with {:ok, guard} <- read_guard(s),
         true <- preview.floor == guard["floor_us"] and preview.candidate >= s.clock_high,
         {:ok, %{digest: ^expected}} <-
           Jarvis.Journal.Retention.preview(s.journal, preview.candidate),
         {:ok, anchor} <-
           H.ExpiryClock.confirm(
             preview,
             wall(),
             mono(),
             s.journal.limits["clock_jump_tolerance_us"]
           ),
         :ok <- persist_floor(s, guard, preview.candidate) do
      {:ok, anchor}
    else
      _ -> {:error, :clock_uncertain}
    end
  end

  defp wall, do: System.system_time(:microsecond)
  defp mono, do: System.monotonic_time(:microsecond)
  defp clock_closed?(%{lock: nil}), do: false
  defp clock_closed?(%{maintenance: job}) when not is_nil(job), do: false

  defp clock_closed?(s),
    do:
      (not H.CollectionControl.configured?(s.config) or H.CollectionControl.paused?(s.config)) and
        match?(
          %{phase: :closed, persistence_pending: false, storage_busy: false},
          Jarvis.gate_health(s.gate)
        )

  defp read_guard(%{lock: nil}), do: {:error, :clock_uncertain}

  defp read_guard(s) do
    with {:ok, bytes} <- H.PrivateFiles.read(s.config, s.config.guard_dir, "guard"),
         {:ok, %{"phase" => "stable", "token" => token, "floor_us" => floor} = guard} <-
           JSON.decode(bytes),
         true <- token == s.journal.guard and is_integer(floor) and floor >= 0 do
      {:ok, guard}
    else
      _ -> {:error, :clock_uncertain}
    end
  end

  defp persist_floor(_, %{"floor_us" => floor}, cut) when cut <= floor, do: :ok

  defp persist_floor(s, guard, cut),
    do:
      H.PrivateFiles.write(
        s.config,
        s.config.guard_dir,
        "guard",
        JSON.encode!(%{guard | "floor_us" => cut})
      )

  # ProfileOwner retains the exclusive gate/lock while one monitored operation
  # owns the expensive work. It can still receive lock loss and native binding
  # events. A mutation with uncertain publication forces verified reopen.
  defp maintenance(s, from, kind, run) do
    owner = self()
    token = make_ref()

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:sensitive, true)
          result = run.()
          send(owner, {:maintenance_result, token, self(), result})
        end,
        [:link, :monitor]
      )

    {:noreply, %{s | maintenance: %{pid: pid, ref: ref, token: token, from: from, kind: kind}}}
  end

  defp complete_maintenance(%{kind: :clock_preview}, {:ok, preview}, s) do
    {{:ok, Map.take(preview, [:id, :floor, :candidate, :due, :affected])},
     %{s | clock_preview: preview}}
  end

  defp complete_maintenance(%{kind: :clock_confirm}, {:ok, anchor}, s) do
    {:ok, %{s | clock: anchor, clock_high: anchor.utc}}
  end

  defp complete_maintenance(%{kind: :clock_confirm}, _, s) do
    {{:error, :clock_uncertain}, %{s | clock: nil}}
  end

  defp complete_maintenance(%{kind: :forget_preview}, {:ok, plan}, s) do
    preview =
      Map.merge(Map.take(plan, [:scope, :original, :digest, :originals, :affected]), %{
        id: H.id(),
        expires: mono() + 60_000_000
      })

    {{:ok, Map.drop(preview, [:expires])}, Map.put(s, :forget, preview)}
  end

  defp complete_maintenance(%{kind: :retire_preview}, {:ok, selection}, s) do
    review = %{id: H.id(), expires: mono() + 60_000_000, selection: selection}
    public = selection |> Map.delete(:proof) |> Map.put(:id, review.id)
    {{:ok, public}, Map.put(s, :retirement, review)}
  end

  defp complete_maintenance(%{kind: :restore_preview}, {:ok, preview}, s) do
    value = Map.merge(preview, %{id: H.id(), expires: mono() + 60_000_000})
    {{:ok, Map.drop(value, [:expires, :proof])}, Map.put(s, :restore, value)}
  end

  defp complete_maintenance(%{kind: :limits_review}, {:ok, review}, s) do
    preview = Map.put(review, :id, H.id())
    fence = %{id: preview.id, revision: preview.revision, expires: mono() + 60_000_000}
    {{:ok, preview}, Map.put(s, :limits_review, fence)}
  end

  defp complete_maintenance(_, result, s), do: {result, s}

  @impl true
  def handle_info({:register_gate, gate, cap}, %{gate: gate} = s),
    do: {:noreply, %{s | cap: cap, controller: nil}}

  def handle_info(
        {:maintenance_result, token, pid, result},
        %{maintenance: %{token: token, pid: pid} = job} = s
      ) do
    Process.demonitor(job.ref, [:flush])

    case result do
      {:restart, reply} ->
        GenServer.reply(job.from, reply)
        {:stop, :normal, %{s | maintenance: nil}}

      other ->
        :ok = Jarvis.maintenance_leave(s.gate)
        {reply, next} = complete_maintenance(job, other, %{s | maintenance: nil})
        GenServer.reply(job.from, reply)
        {:noreply, next}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, %{maintenance: %{ref: ref, pid: pid} = job} = s) do
    GenServer.reply(job.from, {:error, :recovery_required})
    # Do not assume a failed worker had no external effect.
    {:stop, :maintenance_interrupted, %{s | maintenance: nil}}
  end

  def handle_info({:DOWN, _, :process, gate, _}, %{gate: gate} = s),
    do: {:stop, :gate_lost, s}

  def handle_info({port, {:exit_status, _}}, %{lock: {:port, port}} = s),
    do: {:stop, :profile_lock_lost, s}

  def handle_info({:EXIT, repo, _}, %{journal: %{db: repo}} = s),
    do: {:stop, :repository_lost, s}

  def handle_info({:EXIT, port, _}, %{lock: {:port, port}} = s),
    do: {:stop, :profile_lock_lost, s}

  # Gate and maintenance workers have monitors with their own terminal handling.
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    if s.maintenance do
      Process.unlink(s.maintenance.pid)
      Process.exit(s.maintenance.pid, :kill)
    end

    if Process.alive?(s.gate), do: GenServer.stop(s.gate, :normal)
    if s.lock && s.journal, do: Jarvis.Journal.Database.close(s.journal.db)
    H.ProfileLock.close(s.lock)
  end

  defp confirm_restriction(s, preview, guard) do
    case Jarvis.Journal.Restriction.preview(s.journal, preview.scope, preview.original) do
      {:ok, %{digest: digest}} when digest == preview.digest ->
        pending = %{
          "scope" => preview.scope,
          "original" => preview.original,
          "digest" => digest,
          "operation" => H.id(),
          "next_token" => H.id()
        }

        restricting = Map.merge(guard, %{"phase" => "restricting", "pending" => pending})

        result =
          with :ok <-
                 H.PrivateFiles.write(
                   s.config,
                   s.config.guard_dir,
                   "guard",
                   JSON.encode!(restricting)
                 ),
               {:ok, _} <-
                 H.JournalProfile.finish_restriction(
                   s.config,
                   s.journal,
                   restricting,
                   pending
                 ),
               do: :ok

        {:restart, if(result == :ok, do: :ok, else: {:error, :recovery_required})}

      _ ->
        {:error, :stale_preview}
    end
  end

  defp apply_limits(s, id, limits) do
    case H.JournalProfile.activate_limits(s.config, s.journal, id, limits) do
      {:ok, _} -> {:restart, {:ok, :restart_required}}
      {:error, reason} = error when reason in [:capacity, :invalid_settings] -> error
      _ -> {:restart, {:error, :recovery_required}}
    end
  end

  defp stage_restore(s, guard, preview, floor) do
    case H.Backup.stage(s.config, s.journal, guard, preview, floor) do
      {:ok, :restart_required} -> {:restart, {:ok, :restart_required}}
      {:error, :publication_uncertain} -> {:restart, {:error, :recovery_required}}
      error -> error
    end
  end
end
