defmodule NookDesktop.JarvisHost.Checkout do
  @moduledoc "Independent, authorized checkout observation. No desktop or browser dependency."
  use GenServer
  alias NookDesktop.JarvisHost, as: H
  alias H.Trace
  @server NookDesktop.Jarvis
  @source "checkout"
  @heartbeat 1_000
  @worker_timeout 150_000
  @backfill_recheck 300_000

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)
  def status, do: GenServer.call(__MODULE__, :status)
  def grant(id, allowed), do: GenServer.call(__MODULE__, {:grant, id, allowed}, 10_000)
  def preferences(prefs), do: GenServer.call(__MODULE__, {:preferences, prefs}, 10_000)
  def pause, do: GenServer.call(__MODULE__, {:pause, true}, 10_000)
  def resume, do: GenServer.call(__MODULE__, {:pause, false}, 10_000)

  @impl true
  def init(_config) do
    Process.flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :poll, 0)

    {:ok,
     %{
       generation: nil,
       seq: 0,
       projects: [],
       route: nil,
       paused: false,
       configured: false,
       worker: nil,
       cursor: %{},
       backfill_cursor: %{},
       deferred_backfill: %{},
       next: nil,
       index: 0,
       results: %{}
     }}
  end

  @impl true
  def handle_call(:status, _, s) do
    {:reply, Map.take(s, [:projects, :route, :paused, :configured, :results]), s}
  end

  def handle_call({:grant, project, allowed}, _, s) when is_boolean(allowed) do
    # Persist denial first, so a crash cannot restore an obsolete grant. The
    # runtime generation fence completes before the successful reply.
    result = H.Registry.checkout_grant(project, allowed)

    Trace.emit(
      :checkout_authority,
      Map.merge(Trace.outcome(result), %{
        component: :checkout,
        stage: :persist_grant,
        project: project,
        authority: allowed
      })
    )

    case result do
      :ok ->
        next = s |> disconnect() |> sync()
        {:reply, if(next.configured, do: :ok, else: {:error, :authority_sync_failed}), next}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call({:preferences, prefs}, _, s) do
    # A route change invalidates all in-flight results before acknowledging
    # the preference. A pin change alone never controls checkout authority.
    result = H.Registry.preferences(prefs)
    next = if result == :ok, do: sync(s), else: s

    {:reply,
     if(result == :ok and not next.configured,
       do: {:error, :authority_sync_failed},
       else: result
     ), next}
  end

  def handle_call({:pause, paused}, _, s) do
    persisted = H.Registry.checkout_pause(paused)

    Trace.emit(
      :checkout_authority,
      Map.merge(Trace.outcome(persisted), %{
        component: :checkout,
        stage: :persist_pause,
        paused: paused
      })
    )

    case persisted do
      :ok ->
        resume_result = if paused, do: :ok, else: Jarvis.resume(@server)
        next = s |> disconnect() |> sync()

        result =
          if resume_result == :ok and next.configured and next.paused == paused,
            do: :ok,
            else: {:error, :pause_sync_failed}

        {:reply, result, next}

      error ->
        # Still stop locally if durable pause failed. Do not claim persistence.
        next = if paused, do: disconnect(s), else: s
        if paused, do: Jarvis.pause(@server)
        {:reply, error, next}
    end
  end

  @impl true
  def handle_info(:poll, s) do
    s = s |> sync() |> heartbeat() |> maybe_launch()
    Process.send_after(self(), :poll, @heartbeat)
    {:noreply, s}
  end

  def handle_info(
        {:checkout_result, token, history, work, investigation},
        %{worker: %{token: token} = worker} = s
      ) do
    Process.demonitor(worker.monitor, [:flush])
    s = %{s | worker: nil}
    # Recheck persistent authority before admission. A changed authority also
    # invalidates the runtime generation, which is checked on every batch.
    s = sync(s)

    if worker.generation == s.generation and worker.project in s.projects and not s.paused do
      next =
        Trace.with_context(worker_fields(worker), fn ->
          next = settle(s, worker, history, work)
          settle_investigation(next, worker, investigation)
        end)

      {:noreply, next}
    else
      Trace.emit(
        :checkout_cancelled,
        Map.merge(worker_fields(worker), %{reason: :authority_invalidated})
      )

      {:noreply, s}
    end
  end

  def handle_info(
        {:DOWN, monitor, :process, _, reason},
        %{worker: %{monitor: monitor} = worker} = s
      ) do
    Trace.emit(
      :checkout_cancelled,
      Map.merge(worker_fields(worker), %{status: :failed, reason: reason})
    )

    {:noreply, put_result(%{s | worker: nil}, worker.project, :worker_failed)}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp sync(s) do
    policy = H.Registry.checkout_policy()
    prefs = H.Registry.preferences()
    runtime = Jarvis.snapshot(@server)
    paused = policy.paused or runtime.mode == :paused
    projects = if paused, do: [], else: policy.projects
    route = H.World.background_route(runtime.routes, prefs.model, projects != [], true)
    s = if projects != s.projects or paused != s.paused, do: disconnect(s), else: s

    # This process is the only background route owner in the independent host.
    # Even an unavailable model must not stop deterministic acquisition.
    with :ok <- Jarvis.configure_checkout(@server, projects),
         :ok <- Jarvis.configure_background(@server, route),
         :ok <- apply_pause(policy.paused, runtime.mode) do
      if not s.configured or s.projects != projects or s.paused != paused or s.route != route do
        Trace.emit(:checkout_authority, %{
          component: :checkout,
          configured: true,
          paused: paused,
          route: route,
          project_count: length(projects)
        })
      end

      %{s | projects: projects, paused: paused, route: route, configured: true}
    else
      error ->
        Trace.emit(
          :checkout_authority,
          Map.merge(Trace.outcome(error), %{component: :checkout, configured: false})
        )

        %{disconnect(s) | configured: false, projects: [], route: nil}
    end
  end

  defp apply_pause(true, :running), do: Jarvis.pause(@server)
  defp apply_pause(_, _), do: :ok

  defp heartbeat(%{configured: true, paused: false, projects: [_ | _]} = s) do
    s =
      if s.generation do
        s
      else
        case Jarvis.connect_source(@server, @source) do
          {:ok, generation} ->
            Trace.emit(:checkout_connection, %{
              component: :checkout,
              status: :connected,
              generation: generation
            })

            %{s | generation: generation, seq: 0}

          error ->
            Trace.emit(
              :checkout_connection,
              Map.merge(Trace.outcome(error), %{component: :checkout})
            )

            s
        end
      end

    if s.generation do
      case send_batch(s, [{:heartbeat, %{}}]) do
        {:ok, next} ->
          next

        {:error, reason} ->
          Trace.emit(:checkout_connection, %{
            component: :checkout,
            stage: :heartbeat,
            status: :error,
            reason: reason,
            generation: s.generation
          })

          disconnect(s)
      end
    else
      s
    end
  end

  defp heartbeat(s), do: s

  defp maybe_launch(%{worker: worker} = s) when not is_nil(worker) do
    if System.monotonic_time(:millisecond) >= worker.deadline do
      put_result(cancel(s, :acquisition_timeout), worker.project, :acquisition_timeout)
    else
      s
    end
  end

  defp maybe_launch(
         %{configured: true, paused: false, generation: generation, projects: [_ | _]} = s
       )
       when not is_nil(generation) do
    now = System.monotonic_time(:millisecond)

    if is_nil(s.next) or s.next <= now do
      project = Enum.at(s.projects, rem(s.index, length(s.projects)))

      case Jarvis.checkout_position(@server, project) do
        {:ok, %{"frontier" => previous, "progress" => progress} = position} ->
          owner = self()
          token = make_ref()
          cursor = s.cursor[project]
          candidates = get_in(position, ["backfill", "candidates"]) || []
          deferred = s.deferred_backfill[project]
          {eligible, off_chain} = partition_backfills(candidates, previous, deferred, now)
          deferred_until = if off_chain != [], do: deferred.expires_at, else: nil
          repair = next_backfill(eligible, s.backfill_cursor[project])
          trace = Trace.id()

          fields = %{
            component: :checkout,
            project: project,
            trace: trace,
            generation: generation,
            frontier: previous,
            commit: get_in(progress, ["commit"]),
            offset: get_in(progress, ["next"]),
            paths: get_in(progress, ["paths"]),
            timeout_ms: @worker_timeout
          }

          Trace.emit(:checkout_started, fields)

          if reconciliation = position["reconciliation"] do
            Trace.emit(:history_reconciled, %{
              component: :checkout,
              project: project,
              trace: trace,
              stage: :retained_position,
              frontier: reconciliation["previous"],
              base: reconciliation["base"],
              head: reconciliation["head"],
              count: reconciliation["count"],
              retained: true
            })
          end

          {pid, monitor} =
            :erlang.spawn_opt(
              fn ->
                Process.flag(:sensitive, true)

                Trace.with_context(fields, fn ->
                  try do
                    history =
                      H.Work.acquire_history(
                        project,
                        previous,
                        H.Registry,
                        progress,
                        position["recovery_bases"] || []
                      )

                    history =
                      case {history, repair} do
                        {{:ok, nil, 0}, %{} = candidate} ->
                          result =
                            Trace.with_context(
                              %{
                                commit: candidate["commit"],
                                offset: candidate["next"],
                                paths: candidate["paths"]
                              },
                              fn ->
                                Trace.emit(:history_page, %{
                                  component: :checkout,
                                  stage: :backfill,
                                  status: :started,
                                  parent: candidate["parent"]
                                })

                                result =
                                  H.Work.acquire_backfill(
                                    project,
                                    previous,
                                    H.Registry,
                                    candidate
                                  )

                                Trace.emit(
                                  :history_page,
                                  Map.merge(Trace.outcome(result), %{
                                    component: :checkout,
                                    stage: :backfill
                                  })
                                )

                                result
                              end
                            )

                          {:backfill, candidate["commit"], result}

                        {{:ok, nil, 0}, nil} ->
                          case position["older"] do
                            %{"state" => "pending", "child" => child} = older
                            when is_binary(previous) ->
                              {:older, child,
                               H.Work.acquire_older(project, previous, H.Registry, older)}

                            _ ->
                              history
                          end

                        _ ->
                          history
                      end

                    work =
                      H.Work.acquire_project(
                        H.Work.project_grant(project),
                        H.Registry,
                        cursor,
                        :checkout
                      )

                    investigation =
                      case {history, position["investigation"]} do
                        {{:ok, nil, 0}, %{} = request} ->
                          {request["id"],
                           H.Work.acquire_investigation(project, previous, H.Registry, request)}

                        {{kind, _, _}, %{} = request} when kind in [:older, :backfill] ->
                          {request["id"],
                           H.Work.acquire_investigation(project, previous, H.Registry, request)}

                        _ ->
                          nil
                      end

                    send(owner, {:checkout_result, token, history, work, investigation})
                  rescue
                    error ->
                      Trace.exception(:worker_exception, error, __STACKTRACE__, %{
                        stage: :checkout_acquisition
                      })

                      send(
                        owner,
                        {:checkout_result, token, {:error, :history_acquisition_failed},
                         {:error, :work_acquisition_failed}, nil}
                      )
                  catch
                    kind, _ ->
                      Trace.emit(:worker_exception, %{stage: :checkout_acquisition, reason: kind})

                      send(
                        owner,
                        {:checkout_result, token, {:error, :history_acquisition_failed},
                         {:error, :work_acquisition_failed}, nil}
                      )
                  end
                end)
              end,
              [:link, :monitor]
            )

          worker = %{
            token: token,
            pid: pid,
            monitor: monitor,
            project: project,
            trace: trace,
            started: now,
            generation: generation,
            previous: previous,
            off_chain: off_chain,
            deferred_until: deferred_until,
            deadline: now + @worker_timeout
          }

          %{s | worker: worker, next: now + H.Work.interval_ms(), index: s.index + 1}

        error ->
          Trace.emit(
            :checkout_position,
            Map.merge(Trace.outcome(error), %{component: :checkout, project: project})
          )

          put_result(%{s | next: now + H.Work.interval_ms()}, project, :frontier_unavailable)
      end
    else
      s
    end
  end

  defp maybe_launch(s), do: s

  @doc false
  def partition_backfills(candidates, frontier, deferred, now) do
    # Proofs are tied to the exact immutable observed tip. No global or
    # permanent blacklist, and no retained content is removed.
    commits =
      case deferred do
        %{frontier: ^frontier, commits: commits, expires_at: expires_at}
        when is_binary(frontier) and expires_at > now ->
          commits

        _ ->
          []
      end

    {outside, eligible} = Enum.split_with(candidates, &(&1["commit"] in commits))
    {eligible, Enum.map(outside, & &1["commit"])}
  end

  @doc false
  def next_backfill(candidates, cursor) do
    Enum.find(candidates, fn row -> is_nil(cursor) or row["commit"] > cursor end) ||
      List.first(candidates)
  end

  defp settle(s, worker, history, work) do
    project = worker.project

    s =
      case history do
        {:backfill, commit, _} ->
          %{s | backfill_cursor: Map.put(s.backfill_cursor, project, commit)}

        _ ->
          s
      end

    {s, history_status, backfill_status} =
      case history do
        {:ok, nil, 0} ->
          {s, :current, :not_scheduled}

        {:older, child, {:ok, sample}} ->
          data = %{project_id: project, sample: sample, previous: worker.previous, child: child}

          case send_batch(s, [{:checkout_older, data}]) do
            {:ok, next} -> {next, :current, {:older, sample["coverage"]}}
            {:error, reason} -> {s, :current, {:admission_failed, reason}}
          end

        {:older, _child, {:error, reason}} ->
          {s, :current, {:history_unavailable, reason}}

        {:backfill, _commit, {:ok, sample}} ->
          data = %{project_id: project, sample: sample, previous: worker.previous}

          case send_batch(s, [{:checkout_backfill, data}]) do
            {:ok, next} ->
              {next, :current, {:committed, 0, sample["coverage"]}}

            {:error, :checkout_frontier_changed} ->
              {s, {:history_unavailable, :checkout_frontier_changed},
               {:admission_failed, :checkout_frontier_changed}}

            {:error, reason} ->
              {s, :current, {:admission_failed, reason}}
          end

        {:backfill, _commit,
         {:error, {:history_stage, :chain, :history_not_current_first_parent}}} ->
          {s, :current, :off_current_chain}

        {:backfill, _commit, {:error, :checkout_frontier_changed}} ->
          {s, {:history_unavailable, :checkout_frontier_changed},
           {:history_unavailable, :checkout_frontier_changed}}

        {:backfill, _commit, {:error, reason}} ->
          {s, :current, {:history_unavailable, reason}}

        {:reconcile, base, head} ->
          data = %{project_id: project, previous: worker.previous, base: base, head: head}

          case send_batch(s, [{:checkout_reconcile, data}]) do
            {:ok, next} -> {next, {:reconciled, base, head}, :not_scheduled}
            {:error, reason} -> {s, {:admission_failed, reason}, :not_scheduled}
          end

        {:ok, sample, remaining} ->
          data = %{project_id: project, sample: sample, previous: worker.previous}

          case send_batch(s, [{:checkout_commit, data}]) do
            {:ok, next} -> {next, {:committed, remaining, sample["coverage"]}, :not_scheduled}
            {:error, reason} -> {s, {:admission_failed, reason}, :not_scheduled}
          end

        {:error, reason} ->
          {s, {:history_unavailable, reason}, :not_scheduled}
      end

    {s, work_status} =
      case work do
        {:ok, samples, cursor, status, facts, manifest} ->
          entries = [
            {:project_status, %{project_id: project, facts: facts}},
            {:checkout_manifest, manifest}
            | Enum.map(samples, fn sample ->
                {:work_sample, %{project_id: project, sample: sample}}
              end)
          ]

          case send_batch(s, entries) do
            {:ok, next} -> {%{next | cursor: Map.put(next.cursor, project, cursor)}, status}
            {:error, reason} -> {s, {:admission_failed, reason}}
          end

        {:error, reason} ->
          {s, {:working_tree_unavailable, reason}}
      end

    Trace.emit(
      :checkout_finished,
      Map.merge(worker_fields(worker), status_fields(history_status, :history))
    )

    Trace.emit(
      :checkout_finished,
      Map.merge(worker_fields(worker), status_fields(work_status, :working))
    )

    backfill_commit =
      case history do
        {:backfill, commit, _} -> commit
        _ -> nil
      end

    if backfill_status != :not_scheduled do
      Trace.emit(
        :checkout_finished,
        worker_fields(worker)
        |> Map.put(:commit, backfill_commit)
        |> Map.merge(status_fields(backfill_status, :backfill))
      )
    end

    off_chain =
      cond do
        history_status != :current ->
          []

        backfill_status == :off_current_chain ->
          Enum.uniq([backfill_commit | worker.off_chain]) |> Enum.sort()

        true ->
          worker.off_chain
      end

    expires_at = worker.deferred_until || System.monotonic_time(:millisecond) + @backfill_recheck

    deferred =
      if off_chain == [],
        do: Map.delete(s.deferred_backfill, project),
        else:
          Map.put(s.deferred_backfill, project, %{
            frontier: worker.previous,
            commits: off_chain,
            expires_at: expires_at
          })

    s = %{s | deferred_backfill: deferred}

    s =
      if advancing_history?(history_status) or match?({:older, _}, backfill_status),
        do: %{s | next: System.monotonic_time(:millisecond) + @heartbeat},
        else: s

    put_result(s, project, %{
      history: history_status,
      working: work_status,
      backfill: backfill_status,
      off_chain: off_chain,
      backfill_commit: backfill_commit,
      observed_frontier: if(history_status == :current, do: worker.previous, else: nil),
      finished_at_ms: System.system_time(:millisecond)
    })
  end

  # Make actual admitted backlog progress promptly. Idle or failed scans
  # retain the normal interval. maybe_launch/1 still rotates projects.
  defp settle_investigation(s, _worker, nil), do: s

  defp settle_investigation(s, worker, {id, result}) do
    {sample, reason} =
      case result do
        {:ok, sample} -> {sample, nil}
        {:error, reason} -> {nil, Jarvis.Core.WorldModel.Investigation.reason(reason)}
      end

    data = %{
      project_id: worker.project,
      previous: worker.previous,
      request_id: id,
      sample: sample,
      reason: reason
    }

    case send_batch(s, [{:checkout_investigation, data}]) do
      {:ok, next} ->
        Trace.emit(:history_page, %{
          component: :checkout,
          stage: :investigation,
          project: worker.project,
          resource: id,
          status: if(sample, do: :acquired, else: :failed),
          reason: reason,
          offset: if(sample, do: sample["offset"]),
          bytes: if(sample, do: byte_size(sample["text"]))
        })

        if sample, do: %{next | next: System.monotonic_time(:millisecond)}, else: next

      {:error, cause} ->
        Trace.emit(:history_page, %{
          component: :checkout,
          stage: :investigation,
          project: worker.project,
          resource: id,
          status: :error,
          reason: cause
        })

        s
    end
  end

  defp advancing_history?({:reconciled, _, _}), do: true
  defp advancing_history?({:committed, _, _}), do: true
  defp advancing_history?(_), do: false

  defp worker_fields(worker),
    do: %{
      component: :checkout,
      project: worker.project,
      trace: worker.trace,
      generation: worker.generation,
      frontier: worker.previous,
      duration_ms: System.monotonic_time(:millisecond) - worker.started
    }

  defp status_fields({:older, coverage}, stage),
    do: status_fields({:committed, 0, coverage}, stage)

  defp status_fields({:committed, remaining, coverage}, stage),
    do: %{
      stage: stage,
      status: :committed,
      chain_count: remaining,
      paths: coverage["paths"],
      offset: coverage["offset"],
      examined: coverage["examined"],
      included: coverage["included"],
      withheld: coverage["withheld"],
      remaining: coverage["remaining"],
      partial: coverage["partial"]
    }

  defp status_fields({:reconciled, base, head}, stage),
    do: %{stage: stage, status: :reconciled, base: base, head: head}

  defp status_fields({:partial_samples, count, errors}, stage),
    do: %{
      stage: stage,
      status: :partial_samples,
      count: count,
      reason: {:resource_errors, errors}
    }

  defp status_fields({:resource_unavailable, errors}, stage),
    do: %{stage: stage, status: :resource_unavailable, reason: {:resource_errors, errors}}

  defp status_fields({status, reason}, stage), do: %{stage: stage, status: status, reason: reason}
  defp status_fields(status, stage), do: %{stage: stage, status: status}

  defp send_batch(s, entries) do
    batch =
      Enum.with_index(entries, s.seq + 1)
      |> Enum.map(fn {{kind, data}, sequence} ->
        struct!(Jarvis.Observation,
          source_id: @source,
          generation: s.generation,
          sequence: sequence,
          kind: kind,
          data: data
        )
      end)

    result = Jarvis.ingest_batch(@server, batch)

    unless entries == [{:heartbeat, %{}}] do
      Trace.emit(
        :checkout_admission,
        Map.merge(Trace.outcome(result), %{
          component: :checkout,
          sequence: s.seq + 1,
          count: length(batch),
          generation: s.generation
        })
      )
    end

    case result do
      :ok -> {:ok, %{s | seq: s.seq + length(batch)}}
      error -> error
    end
  end

  defp put_result(s, project, result), do: %{s | results: Map.put(s.results, project, result)}

  defp cancel(s, reason \\ :authority_invalidated)
  defp cancel(%{worker: nil} = s, _), do: s

  defp cancel(s, reason) do
    Trace.emit(
      :checkout_cancelled,
      Map.merge(worker_fields(s.worker), %{status: :cancelled, reason: reason})
    )

    Process.demonitor(s.worker.monitor, [:flush])
    Process.exit(s.worker.pid, :kill)
    %{s | worker: nil}
  end

  defp disconnect(s) do
    s = cancel(s)

    if s.generation do
      result = Jarvis.disconnect_source(@server, @source, s.generation)

      Trace.emit(
        :checkout_connection,
        Map.merge(Trace.outcome(result), %{
          component: :checkout,
          stage: :disconnect,
          generation: s.generation
        })
      )
    end

    %{
      s
      | generation: nil,
        seq: 0,
        next: nil,
        cursor: %{},
        backfill_cursor: %{},
        deferred_backfill: %{},
        results: %{}
    }
  end

  @impl true
  def terminate(_, s) do
    cancel(s, :shutdown)
    :ok
  end
end
