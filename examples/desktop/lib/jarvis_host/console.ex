defmodule NookDesktop.JarvisHost.Console do
  @moduledoc "Private ordinary HTTP forms. No private LiveView socket or legacy provider action."
  import Plug.Conn
  alias NookDesktop.JarvisHost, as: H
  alias NookDesktop.JarvisHost.TaskReview
  @cookie "_nook_jarvis"
  @max_body 16_384

  def init(opts), do: opts

  def call(%{request_path: "/jarvis"} = conn, _) do
    conn = conn |> security_headers() |> fetch_cookies() |> fetch_query_params()

    cond do
      conn.query_params["trace"] == "1" -> trace_response(conn)
      conn.query_params["report"] == "1" -> report_response(conn)
      Process.whereis(H.Session) && Process.whereis(H.ProfileOwner) -> dispatch(conn)
      true -> startup_page(conn)
    end
  rescue
    _ ->
      respond(
        conn,
        503,
        "<p>Private operation unavailable. Refresh and check the operation receipt before retrying.</p>"
      )
  catch
    :exit, _ ->
      respond(
        conn,
        503,
        "<p>Private operation unavailable. Check the operation receipt before retrying.</p>"
      )
  end

  def call(conn, _), do: conn

  defp security_headers(conn) do
    conn
    |> put_resp_header("cache-control", "no-store, max-age=0")
    # Same-origin form navigation must preserve the exact Origin header.
    # Cross-origin referrers are still suppressed.
    |> put_resp_header("referrer-policy", "same-origin")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("x-frame-options", "DENY")
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; style-src 'self'"
    )
  end

  def same_origin?(conn) do
    expected = "http://127.0.0.1:#{NookDesktop.DashboardEndpoint.config(:url)[:port]}"

    conn.remote_ip == {127, 0, 0, 1} and conn.host == "127.0.0.1" and
      conn.port == NookDesktop.DashboardEndpoint.config(:url)[:port] and
      get_req_header(conn, "origin") == [expected]
  end

  # No session creation or runtime call. A wedged runtime can still be
  # diagnosed; reject browser cross-origin requests and non-loopback peers.
  defp local_read?(conn) do
    port = NookDesktop.DashboardEndpoint.config(:url)[:port]
    expected = "http://127.0.0.1:#{port}"

    conn.method == "GET" and conn.host == "127.0.0.1" and conn.port == port and
      conn.remote_ip == {127, 0, 0, 1} and get_req_header(conn, "origin") in [[], [expected]] and
      get_req_header(conn, "sec-fetch-site") in [[], ["none"], ["same-origin"]]
  end

  defp trace_response(conn) do
    if local_read?(conn) do
      snapshot = H.Trace.snapshot(1024)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(if(snapshot["available"], do: 200, else: 503), JSON.encode!(snapshot))
      |> halt()
    else
      respond(conn, 403, "<p>Trace is available only to the local development host.</p>")
    end
  end

  # Qualification polls the same work-result projection without opening or
  # rotating a browser session. Process presence is necessary, not sufficient:
  # the actual synchronous projection must also return successfully.
  defp report_response(conn),
    do: respond(conn, 403, "<p>Open the local Jarvis console to review recorded work.</p>")

  defp dispatch(%{method: "GET"} = conn) do
    if local_read?(conn) do
      open_page(conn)
    else
      respond(conn, 403, "<p>Open Jarvis from Menu Nook.</p>")
    end
  end

  defp dispatch(%{method: "POST"} = conn) do
    with true <- same_origin?(conn),
         [type] <- get_req_header(conn, "content-type"),
         true <-
           type == "application/x-www-form-urlencoded" or
             String.starts_with?(type, "application/x-www-form-urlencoded;"),
         {:ok, body, conn} <-
           read_body(conn, length: @max_body, read_length: @max_body, read_timeout: 2_000),
         true <- byte_size(body) <= @max_body,
         pairs <- Enum.to_list(URI.query_decoder(body)),
         true <- length(pairs) == map_size(Map.new(pairs)) do
      post(conn, Map.new(pairs))
    else
      _ -> respond(conn, 403, "<p>Request rejected.</p>")
    end
  end

  defp dispatch(conn), do: respond(conn, 405, "<p>Method not allowed.</p>")

  defp open_page(conn) do
    case H.Session.open() do
      {:ok, session, previews} ->
        conn
        |> put_resp_cookie(@cookie, session.token,
          http_only: true,
          same_site: "Strict",
          path: "/jarvis",
          secure: conn.scheme == :https
        )
        |> page(session, previews)

      {:error, :unavailable} ->
        reconnect(conn)
    end
  end

  defp startup_page(conn) do
    if local_read?(conn) do
      case H.Availability.status() do
        :recovery_required ->
          conn
          |> put_resp_header("refresh", "5; url=/jarvis")
          |> respond(503, "<h2>Recording unavailable</h2><p>Jarvis could not open its private recording store. It is retrying. No recording is confirmed. If this persists, check the current installation.</p>")

        :setup_required ->
          respond(conn, 503, "<h2>Setup required</h2><p>Jarvis has no configured recording profile. Complete workstation setup first.</p>")

        _ ->
          reconnect(conn)
      end
    else
      respond(conn, 403, "<p>Open Jarvis from Menu Nook.</p>")
    end
  end

  defp reconnect(conn) do
    conn
    |> put_resp_header("refresh", "2; url=/jarvis")
    |> respond(503, "<p>Connecting to Menu Nook…</p>")
  end

  defp post(conn, params) do
    token = conn.req_cookies[@cookie]

    with {:ok, session, _} <- H.Session.get(token),
         csrf when is_binary(csrf) <- params["csrf"],
         true <-
           byte_size(csrf) == byte_size(session.csrf) and
             Plug.Crypto.secure_compare(csrf, session.csrf) do
      dispatch(conn, params, session, token)
    else
      {:error, :unauthenticated} when is_binary(token) -> reconnect(conn)
      _ -> respond(conn, 403, "<p>Request rejected.</p>")
    end
  end

  defp dispatch(conn, params, session, token) do
    project = params["project"]

    case {params["action"], dispatch_action(params, project, token)} do
      {action, :ok} when action in ["pause", "resume"] ->
        conn |> put_resp_header("location", "/jarvis") |> send_resp(303, "") |> halt()

      {_, outcome} ->
        conn = put_private(conn, :jarvis_owner, token)
        action_response(outcome, conn, session, token, project)
    end
  end

  defp action_response({:limits_review, review}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Profile storage and clock</h1><p>Settings revision ",
      e(review.revision),
      "</p>",
      budget_summary(review.usage),
      "<p>Database ",
      e(review.database),
      " bytes. Write-ahead log ",
      e(review.wal),
      " bytes. Managed backups ",
      e(review.backups),
      " bytes. Available to this user ",
      e(review.available),
      " bytes.</p>",
      "<p>External memory usage and time to capacity are unknown.</p>",
      "<p>Changes apply to the whole profile. They do not grant source access or change retention periods. Recording resumes automatically when the profile reopens.</p>",
      ordinary_form(
        session,
        nil,
        "limits_confirm",
        hidden("limits_id", review.id) <> limits_fields(review.limits),
        "Confirm new settings"
      ),
      "<p><a href='/jarvis'>Cancel</a></p>"
    ])
  end

  defp action_response({:backup_created, snapshot}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Managed backup created</h1><p>Backup ",
      e(snapshot.id),
      " at recording cut ",
      e(snapshot.cut),
      "</p>",
      ordinary_form(session, nil, "backups", "", "Review managed backups"),
      "<a href='/jarvis'>Back</a>"
    ])
  end

  defp action_response({:backups, entries}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Managed backups</h1>",
      if(entries == [],
        do: "<p>No managed backups.</p>",
        else: "<p>Preview a restore to check compatibility with the current profile.</p>"
      ),
      Enum.map(entries, &backup_row(session, &1)),
      "<a href='/jarvis'>Back</a>"
    ])
  end

  defp action_response({:retire_preview, review}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Delete managed backup</h1><p>Backup ",
      e(review.backup),
      if(review.state == :pending,
        do: " was never published and cannot be restored. It",
        else: [" at recording cut ", e(review.cut)]
      ),
      " has ",
      e(review.bytes),
      " bytes remaining.</p><p>This permanently removes this managed recovery copy. Your active journal and external copies stay unchanged.</p>",
      ordinary_form(
        session,
        nil,
        "retire_confirm",
        hidden("retire_id", review.id),
        "Permanently delete this backup"
      ),
      "<a href='/jarvis'>Cancel</a>"
    ])
  end

  defp action_response({:ok, :retired}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Managed backup deleted</h1>",
      ordinary_form(session, nil, "backups", "", "Review remaining backups"),
      "<a href='/jarvis'>Back</a>"
    ])
  end

  defp action_response({:restore_preview, preview}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Confirm managed restore</h1><p>Backup ",
      e(preview.backup),
      " &middot; saved cut ",
      e(preview.cut),
      " &middot; current cut ",
      e(preview.current_cut),
      "</p><p>Restoring removes post-backup history. Source checkpoints and protected restrictions stay in effect. Recording resumes automatically after the profile reopens.</p>",
      restore_losses(preview.losses),
      ordinary_form(
        session,
        nil,
        "restore_confirm",
        hidden("restore_id", preview.id),
        "Restore exact backup"
      ),
      "<a href='/jarvis'>Cancel</a>"
    ])
  end

  defp action_response({:ok, :restart_required}, conn, _session, _token, _project) do
    reconnect(conn)
  end

  defp action_response({:clock_preview, preview}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Confirm protected clock</h1><p>Candidate UTC ",
      e(DateTime.to_iso8601(DateTime.from_unix!(preview.candidate, :microsecond))),
      ". Previous protected floor in UTC microseconds ",
      e(preview.floor),
      ".</p><p>Expiry would withdraw ",
      e(preview.affected),
      " records including originals and dependent records.</p>",
      Enum.map(preview.due, fn [scope, class, count, bytes] ->
        [
          "<p>Due in ",
          e(scope),
          "/",
          e(class),
          ": ",
          e(count),
          " originals, ",
          e(bytes),
          " bytes.</p>"
        ]
      end),
      ordinary_form(
        session,
        nil,
        "clock_confirm",
        hidden("clock_id", preview.id),
        "Confirm this UTC time"
      ),
      "<p><a href='/jarvis'>Cancel</a></p>"
    ])
  end

  defp action_response({:forget_preview, preview}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Confirm local restriction</h1><p>Original ID: ",
      e(preview.original),
      " · overlapping originals: ",
      e(preview.originals),
      " · total affected artifacts: ",
      e(preview.affected),
      ". This withdraws local evidence and dependent results; it does not certify external or physical erasure.</p>",
      ordinary_form(
        session,
        nil,
        "forget_confirm",
        hidden("forget_id", preview.id),
        "Confirm exact restriction"
      ),
      "<p><a href='/jarvis'>Cancel</a></p>"
    ])
  end

  defp action_response({:corpus, timeline}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Retained originals (JSON Lines)</h1><p>Cut ",
      e(timeline.cut),
      " · omitted ",
      e(timeline.omitted),
      "</p>",
      Enum.map(timeline.records, &original/1),
      "<details><summary>Original JSON Lines</summary><pre>",
      e(Jarvis.Journal.Corpus.jsonl(timeline)),
      "</pre></details>",
      if(timeline.next,
        do:
          ordinary_form(
            session,
            nil,
            "corpus",
            hidden("from_us", Integer.to_string(timeline.from_us)) <>
              hidden("until_us", Integer.to_string(timeline.until_us)) <>
              hidden("cursor", timeline.next),
            "Next page"
          ),
        else: ""
      ),
      "<a href='/jarvis'>Back</a>"
    ])
  end

  defp action_response({:timeline, timeline}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h2>Recent activity</h2><p>Retained records from the last seven days, newest observation first. These labels describe the recorded evidence, not inferred actions or intent.</p>",
      if(timeline.entries == [], do: "<p>No visible records on this page.</p>", else: []),
      "<ol class='activity-list'>",
      Enum.map(timeline.entries, fn row ->
        ["<li><strong>", e(activity_label(row)), "</strong>",
         "<span class='muted'>Observed ", e(collection_time(row.occurred_us)), " UTC</span>",
         "<details><summary>Record details</summary><p>Saved ", e(collection_time(row.recorded_us)),
         " UTC &middot; ", e(row.origin), "</p><p>", e(row.kind), " &middot; ID ", e(row.id), "</p></details></li>"]
      end),
      "</ol><details class='technical'><summary>Timeline diagnostics</summary><p>Journal cut ",
      e(timeline.cut), " &middot; omitted from this page ", e(timeline.omitted), "</p></details>",
      if(timeline.next,
        do:
          ordinary_form(
            session,
            nil,
            "timeline",
            hidden("from_us", Integer.to_string(timeline.from_us)) <>
              hidden("until_us", Integer.to_string(timeline.until_us)) <>
              hidden("cursor", timeline.next),
            "Next page"
          ),
        else: ""
      ),
      "<a href='/jarvis'>Back</a>"
    ])
  end

  defp action_response({:task_resume, view}, conn, _session, _token, _project) do
    respond(conn, 200, [
      "<h1>Resumption evidence</h1><p>",
      e(view.basis),
      " through ",
      TaskReview.time(view.until_us),
      " at admission cut ",
      e(view.cut),
      ". Last revision effective ",
      TaskReview.time(view.effective_us),
      ".</p>",
      TaskReview.resumption(view),
      "<h2>Open questions</h2>",
      TaskReview.questions(view.questions),
      "<h2>Original support</h2>",
      if(view.more_originals, do: "<p>Showing the latest 32 originals.</p>", else: ""),
      Enum.map(view.originals, fn o ->
        [
          "<p>",
          e(o.kind),
          " &middot; ",
          TaskReview.time(o.occurred_us),
          " &middot; ",
          e(o.id),
          "</p>"
        ]
      end),
      "<p><a href='/jarvis'>Back to current work</a></p>"
    ])
  end

  defp action_response({:exact_answer, answer}, conn, session, token, _project) do
    options = resource_options(token, answer.entries)

    respond(conn, 200, [
      "<h1>Authorized evidence</h1><p>",
      e(answer.basis),
      " &middot; ",
      e(answer.status),
      " &middot; memory ",
      e(answer.memory),
      " &middot; cut ",
      e(answer.cut),
      "</p>",
      TaskReview.coverage(answer),
      Enum.map(Map.get(answer, :claims, []), fn claim ->
        [
          "<p><strong>",
          e(claim.basis),
          ":</strong> ",
          e(claim.text),
          "</p>",
          Enum.map(claim.citations, fn c ->
            [
              "<p>Evidence ",
              e(c.id),
              "/",
              e(c.part),
              " bytes ",
              e(hd(c.extent)),
              "–",
              e(List.last(c.extent)),
              "</p>"
            ]
          end)
        ]
      end),
      Enum.map(Map.get(answer, :unresolved, []), fn question ->
        ["<p>Unresolved: ", e(question), "</p>"]
      end),
      if(Map.has_key?(answer, :synthesis),
        do: ["<p>Synthesis: ", e(answer.synthesis), "</p>"],
        else: ""
      ),
      Enum.map(answer.entries, fn row ->
        [
          "<details open><summary>",
          e(row.id),
          " / ",
          e(row.part),
          " · bytes ",
          e(hd(row.extent)),
          "–",
          e(List.last(row.extent)),
          " · ",
          e(row.kind),
          " · ",
          e(Map.get(row, :fidelity, "unknown")),
          " · ",
          TaskReview.discovery(row.discovery),
          "</summary><pre>",
          e(row.bytes),
          "</pre>",
          resource_form(session, row, options),
          "</details>"
        ]
      end),
      "<p><a href='/jarvis'>Back to current work</a></p>"
    ])
  end

  defp action_response({:originals, rows}, conn, session, _token, _project) do
    conn
    |> put_private(:jarvis_owner, session.token)
    |> respond(200, [editor_rows(rows), "<a href='/jarvis'>Back to current work</a>"])
  end

  defp action_response({:work_answer, id}, conn, _session, _token, _project) do
    conn
    |> put_resp_header("location", "/jarvis?answer=" <> id)
    |> send_resp(303, "")
    |> halt()
  end

  defp action_response({:ok, selected, notice}, conn, session, token, _project) do
    page(conn, session, previews(token), selected, notice)
  end

  defp action_response(:ok, conn, session, token, project) do
    page(
      conn,
      session,
      previews(token),
      project,
      "Operation accepted. Review the correlated receipt or preview below."
    )
  end

  defp action_response({:error, reason}, conn, session, token, project) do
    page(conn, session, previews(token), project, "Rejected: #{reason_label(reason)}")
  end

  defp action_response(_, conn, session, token, project) do
    page(
      conn,
      session,
      previews(token),
      project,
      "Operation unavailable. Review receipts before retrying."
    )
  end

  defp previews(token) do
    case H.Session.get(token) do
      {:ok, _, previews} -> previews
      _ -> %{}
    end
  end

  defp reason_label(:snapshot_failed),
    do: "backup creation failed. Review managed backups for any incomplete copy"

  defp reason_label(:inventory_full),
    do: "the managed backup list is full. Review older copies before creating another"

  defp reason_label(:inventory_unavailable), do: "the managed backup list needs recovery"

  defp reason_label(:retirement_unavailable),
    do: "the selected backup could not be verified. Review the backup list again"

  defp reason_label(:cleanup_required),
    do: "deletion was interrupted. Review remaining files from managed backups"

  defp reason_label(:restore_unavailable),
    do: "the selected backup is unavailable or incompatible with this profile"

  defp reason_label(:persistence_pending), do: "disarmed locally; persistence pending"
  defp reason_label(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_label(_), do: "operation unavailable"

  defp action("forget_preview", _, %{"original" => original}, token) do
    case H.Session.forget_preview(token, original) do
      {:ok, preview} -> {:forget_preview, preview}
      error -> error
    end
  end

  defp action("forget_confirm", _, %{"forget_id" => id}, token),
    do: H.Session.forget_confirm(token, id)

  defp action(kind, _, params, token) when kind in ["timeline", "corpus"] do
    read = if kind == "corpus", do: &H.Session.corpus/3, else: &H.Session.timeline/3
    now = System.system_time(:microsecond) + 1

    parsed =
      case params do
        %{"from_us" => from, "until_us" => stop, "cursor" => cursor} ->
          with {lo, ""} <- Integer.parse(from),
               {hi, ""} <- Integer.parse(stop),
               true <-
                 lo >= 0 and hi > lo and hi - lo <= 604_800_000_000 and byte_size(cursor) <= 2048,
               do: {:ok, lo, hi, cursor}

        _ ->
          {:ok, now - 604_800_000_000, now, nil}
      end

    with {:ok, from, until, cursor} <- parsed,
         {:ok, timeline} <-
           read.(token, "desktop", %{from_us: from, until_us: until, cursor: cursor}) do
      {if(kind == "corpus", do: :corpus, else: :timeline),
       Map.merge(timeline, %{from_us: from, until_us: until})}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp action("limits_review", _, _, token) do
    with {:ok, review} <- H.Session.limits_review(token), do: {:limits_review, review}
  end

  defp action("limits_confirm", _, %{"limits_id" => id} = params, token) do
    with {:ok, limits} <- H.ProfileStorage.parse(params),
         do: H.Session.limits_confirm(token, id, limits)
  end

  defp action("backups", _, _, token) do
    with {:ok, entries} <- H.Session.backups(token), do: {:backups, entries}
  end

  defp action("retire_preview", _, %{"backup" => backup}, token) do
    with {:ok, review} <- H.Session.retire_preview(token, backup), do: {:retire_preview, review}
  end

  defp action("retire_confirm", _, %{"retire_id" => id}, token),
    do: H.Session.retire_confirm(token, id)

  defp action("backup_create", _, _, token) do
    case H.Session.backup_create(token) do
      {:ok, snapshot} -> {:backup_created, snapshot}
      error -> error
    end
  end

  defp action("restore_preview", _, %{"backup" => backup}, token) do
    case H.Session.restore_preview(token, backup) do
      {:ok, preview} -> {:restore_preview, preview}
      error -> error
    end
  end

  defp action("restore_confirm", _, %{"restore_id" => id}, token),
    do: H.Session.restore_confirm(token, id)

  defp action("clock_preview", _, _, token) do
    case H.Session.clock_preview(token) do
      {:ok, preview} -> {:clock_preview, preview}
      error -> error
    end
  end

  defp action("clock_confirm", _, %{"clock_id" => id}, token),
    do: H.Session.clock_confirm(token, id)

  defp action(
         "link_resource",
         _,
         %{"selected_task" => selected, "passage" => passage, "label" => label},
         token
       ) do
    with [task, rev] <- String.split(selected, ":", parts: 2),
         {:ok, [id, part, extent]} <- JSON.decode(passage),
         evidence = %{id: id, part: part, extent: extent},
         link = %{field: "resource", value: label, evidence: evidence},
         {:ok, _} <- H.Session.correct_task(token, "desktop", task, rev, link) do
      :ok
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_query}
    end
  end

  defp action(
         "correct_task",
         _,
         %{"task" => task, "revision" => rev, "field" => field, "correction" => correction},
         token
       ) do
    case H.Session.correct_task(token, "desktop", task, rev, %{field: field, value: correction}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp action(
         "select_memory",
         _,
         %{"task" => task, "revision" => revision, "claim" => claim},
         token
       ) do
    case H.Session.select_memory(token, "desktop", task, revision, claim) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp action("resume_task", _, %{"task" => task} = params, token) do
    with {:ok, cut, until_us} <- TaskReview.bounds(params, System.system_time(:microsecond)),
         {:ok, result} <- H.Session.resume_task(token, "desktop", task, cut, until_us),
         do: {:task_resume, result}
  end

  defp action("synthesize_answer", _, %{"question" => question}, token) do
    case H.Session.synthesize_answer(token, "desktop", question) do
      {:ok, answer} -> {:exact_answer, answer}
      error -> error
    end
  end

  defp action("semantic_answer", _, %{"question" => question}, token) do
    case H.Session.semantic_answer(token, "desktop", question) do
      {:ok, answer} -> {:exact_answer, answer}
      error -> error
    end
  end

  defp action("exact_answer", _, %{"question" => question}, token) do
    case H.Session.answer(token, "desktop", question) do
      {:ok, answer} -> {:exact_answer, answer}
      error -> error
    end
  end

  defp action("search_editor", _, %{"terms" => terms}, token) do
    case H.Session.history(token, terms) do
      {:ok, rows} -> {:originals, rows}
      _ -> {:error, :search_unavailable}
    end
  end

  defp action("pause", _, _, _), do: H.Activity.pause()
  defp action("resume", _, _, _), do: H.Activity.resume()

  defp action(_, _, _, _), do: {:error, :unknown_action}

  defp page(conn, session, previews, project \\ nil, notice \\ "") do
    # Do not render any private projection after expiry or session rotation.
    case H.Session.get(session.token) do
      {:ok, _, _} ->
        conn
        |> put_private(:jarvis_owner, session.token)
        |> render_page(session, previews, project, notice)

      _ ->
        reconnect(conn)
    end
  end

  defp render_page(conn, session, _previews, _project, notice),
    do: render_retained(fetch_query_params(conn), session, notice)

  defp budget_summary(nil), do: []

  defp budget_summary(usage) do
    [
      "<h3>Journal storage</h3><p>Metadata ",
      e(usage.metadata_bytes),
      " of ",
      e(usage.limit_bytes),
      " bytes. Retained source parts ",
      e(usage.payload_bytes),
      " bytes. Reusable space ",
      e(usage.reusable_bytes),
      " bytes. ",
      storage_outlook(usage),
      "</p>"
    ]
  end

  defp storage_outlook(%{pressure: :full}), do: "<strong>Capacity reached.</strong>"

  defp storage_outlook(measurement) do
    [
      if(measurement.pressure == :warning, do: "<strong>At least 80% used.</strong> ", else: []),
      e(H.ProfileStorage.forecast(measurement.forecast))
    ]
  end

  defp limits_fields(limits) do
    labels = [
      {"metadata_bytes", "Metadata budget in bytes"},
      {"maintenance_reserve_bytes", "Maintenance headroom in bytes"},
      {"clock_jump_tolerance_us", "Clock jump tolerance in microseconds"}
    ]

    Enum.map_join(labels, fn {name, label} ->
      range = Map.fetch!(Jarvis.Contracts.ProfileLimits.bounds(), name)

      "<label>#{label} <input type='number' name='#{name}' required min='#{range.first}' max='#{range.last}' value='#{limits[name]}'></label>"
    end)
  end

  def intake_summary(%{usage: nil}), do: "Intake unavailable"

  def intake_summary(%{usage: usage, waiting: waiting, storage_busy: busy}) do
    storage = if busy, do: "storage active", else: "storage idle"

    "Pages held #{usage.pages} · Wire bytes #{usage.wire} · Decoded bytes #{usage.decoded} · Waiting #{waiting} · #{storage}"
  end

  defp original(row) do
    [
      "<article><h3>",
      e(row.representation),
      "</h3><p>",
      e(DateTime.from_unix!(row.occurred_us, :microsecond)),
      " UTC &middot; ",
      e(row.id),
      "</p>",
      for %{key: key, bytes_base64: data} <- row.parts, key in ["fields", "text"] do
        bytes = Base.decode64!(data)
        ["<pre>", e(bytes), "</pre>"]
      end,
      "</article>"
    ]
  end

  defp collection_views(status, session, review) do
    counts =
      case H.Session.collection(session.token, "desktop") do
        {:ok, values} -> values
        _ -> %{}
      end

    desktop = H.DesktopTrace.snapshot()
    recorder = desktop[:replay] || desktop["replay"] || %{}
    flags = desktop[:configured] || desktop["configured"] || %{}
    native_state = if is_integer(desktop[:sample_age_ms]) and desktop[:sample_age_ms] <= 2_000,
      do: recorder[:state] || recorder["state"] || :unavailable, else: :stale_or_unavailable

    targets = H.SourceManager.targets()

    rows =
      targets
      |> Enum.sort()
      |> Enum.map(fn {{_, _, kind} = key, t} ->
        path = Enum.join(Enum.reject([t["distribution"], t["root"] || t["origin"] || t["application"] || t["account"]], &is_nil/1), " ")
        worker = Map.get(status.sources, key, :closed)
        row = counts[key]

        ["<tr><td>", e(kind), "<br><small>", e(collection_scope(kind, t)), "</small></td><td>",
         e(path), "</td><td>", e(worker), guest_health(status.guest_health[key]), "</td>",
         collection_counts(row), "</tr>"]
      end)

    details = [
      "<details class='technical' id='collection-diagnostics'><summary>Technical collection diagnostics</summary>",
      "<p>Desktop recorder: <strong>", e(native_state),
      "</strong>. Native committed observations: ", e(recorder[:committed] || recorder["committed"] || "unavailable"),
      "; known lost: ", e(recorder[:known_lost] || recorder["known_lost"] || "unavailable"),
      "; queued bytes: ", e(recorder[:queued_bytes] || recorder["queued_bytes"] || "unavailable"),
      ". These are separate native replay counters, not Journal originals.</p>",
      "<p>Desktop retention: ", e(Map.get(flags, :retain, Map.get(flags, "retain", :unknown))),
      " · Interpretation: ", e(Map.get(flags, :interpret, Map.get(flags, "interpret", :unknown))),
      " · Memory: ", e(Map.get(flags, :memory, Map.get(flags, "memory", :unknown))), "</p>",
      "<p>Retained counts exclude forgotten, expired and derived material; permanent/pinned originals only. Recent means committed in the last 15 minutes. A quiet source is not necessarily broken. Gap rows are not lost-event counts.</p>",
      "<div class='table-scroll'><table><tr><th>Source / mechanism</th><th>Authorized scope</th><th>Worker / guest health</th>",
      "<th>Retained</th><th>Last 15 min</th><th>Last committed / observed (UTC)</th><th>Payload bytes</th><th>Gap reasons</th></tr>",
      rows, "</table></div>",
      "<p>Independent WSL inventory continues while the Windows provider is stopped, provided Ubuntu is running and the exact owner opt-in remains valid. Maintenance pause stops guest acquisition too. Windows OS process logging is independent and continues until the owner removes the native services. Snapshot reconciliation does not capture every transient event or file content.</p></details>"
    ]

    {H.CollectionOverview.render(status, targets, counts, desktop, System.system_time(:millisecond), review), details}
  end

  defp collection_counts(nil), do: "<td colspan='5'>Not available under current read authority</td>"

  defp collection_counts(row) do
    reasons = row.gaps |> Enum.sort() |> Enum.map_join(", ", fn {reason, count} -> "#{reason}: #{count}" end)
    ["<td>", e(row.total), "</td><td>", e(row.recent), "</td><td>", e(collection_time(row.last_recorded_us)),
     "<br><small>Observed: ", e(collection_time(row.last_occurred_us)), "</small></td><td>", e(row.bytes), "</td><td>", e(if(reasons == "", do: "None recorded", else: reasons)), "</td>"]
  end

  defp activity_label(%{process: %{executable: executable, operation: operation} = process}) do
    verb = case operation do
      "start" -> "started"
      "terminate" -> "ended"
      "exit_status" -> "exit status observed"
    end

    outcome = case process do
      %{exit_code: code, exit_basis: :correlated_audit} -> " (exit #{code}, correlated audit)"
      %{exit_code: code} -> " (exit #{code})"
      %{signal: signal} -> " (#{signal})"
      %{exit_basis: :unknown} -> " (exit status unknown)"
      _ -> ""
    end

    executable <> " " <> verb <> outcome
  end
  defp activity_label(row), do: H.CollectionOverview.event_label(row.kind)

  defp collection_time(nil), do: "Never"
  defp collection_time(us) do
    case DateTime.from_unix(us, :microsecond) do
      {:ok, at} -> Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")
      _ -> "Unavailable"
    end
  end

  defp guest_health(nil), do: []
  defp guest_health(%{state: "unavailable"}), do: "<br>Guest collector unavailable"
  defp guest_health(health) do
    age = if health.last_scan_us, do: System.system_time(:microsecond) - health.last_scan_us
    state = cond do
      System.system_time(:millisecond) - health.sampled_ms > 15_000 -> "stale health sample"
      health.state == "degraded" -> "degraded"
      is_nil(age) or age < 0 or age > 90_000_000 -> "stale scan"
      true -> health.state
    end
    ["<br>Guest: ", e(state), " · ", e(health.inventory), " files · ", e(health.pending),
     " pending · scan ", e(collection_time(health.last_scan_us)), " UTC",
     if(health.issue, do: [" · ", e(health.issue)], else: [])]
  end

  defp collection_scope("ubuntu-files", %{"collection_mode" => :independent}), do: "Independent durable metadata inventory"
  defp collection_scope("ubuntu-files", %{"collection_mode" => :unavailable}), do: "Guest consent unavailable"
  defp collection_scope("windows-files", _), do: "Paged metadata inventory"
  defp collection_scope("file-revisions", _), do: "Selected text revisions (16 KiB maximum)"
  defp collection_scope("git", _), do: "Branch / HEAD / dirty status"
  defp collection_scope("windows-processes", _), do: "Sysmon and Windows termination auditing (selected account)"
  defp collection_scope("ubuntu-processes", _), do: "Independent Tetragon lifecycle (selected root and namespace)"
  defp collection_scope(kind, _) when kind in ~w(runs agents gh), do: "Explicit instrumented publisher only"
  defp collection_scope(kind, _) when kind in ~w(chrome-navigation chrome-interaction chrome-document), do: "Explicit armed tab and origin"
  defp collection_scope("notepad", _), do: "Selected window occurrence"
  defp collection_scope(_, _), do: "Selected integration"

  defp render_retained(conn, session, notice) do
    status = H.Activity.status()

    review = [
      "<section class='overview-card review-card'><h2>Review saved evidence</h2>",
      "<p>Browse recorded observations or search saved text. Results cover only your authorized sources, not your complete work history.</p>",
      if(status.host_paused,
        do: "<p>Finish maintenance to return to ordinary evidence review.</p>",
        else: [
          ordinary_form(session, nil, "exact_answer", input("question", "Search saved evidence", 1024), "Find evidence"),
          ordinary_form(session, nil, "timeline", "", "Recent activity"),
          ordinary_form(session, nil, "corpus", "", "Inspect retained originals")
        ]
      ),
      "</section>"
    ]

    {overview, diagnostics} = collection_views(status, session, review)

    body = [
      if(notice != "", do: ["<p class='notice'>", e(notice), "</p>"], else: []),
      overview,
      "<details class='technical'><summary>Experimental work review and questions</summary>",
      if(status.phase == :armed, do: live_summary(session), else: working_summary(session)),
      "</details>",
      diagnostics,
      "<details class='technical maintenance' id='maintenance'",
      if(status.host_paused, do: " open", else: ""),
      "><summary>Storage and maintenance</summary><p>",
      e(intake_summary(status)),
      "</p>",
      if(status.host_paused,
        do: ordinary_form(session, nil, "resume", "", "Finish maintenance"),
        else: ordinary_form(session, nil, "pause", "", "Stop for maintenance")
      ),
      if(status.host_paused, do: maintenance_forms(session), else: []),
      "</details>"
    ]

    conn =
      if status.phase != :armed and not status.host_paused,
        do: put_resp_header(conn, "refresh", "2; url=/jarvis"),
        else: conn

    respond(conn, 200, body)
  end

  defp maintenance_forms(session) do
    [
      ordinary_form(session, nil, "clock_preview", "", "Preview protected clock"),
      ordinary_form(
        session,
        nil,
        "forget_preview",
        input("original", "Original ID", 32),
        "Preview local restriction"
      ),
      ordinary_form(
        session,
        nil,
        "limits_review",
        "",
        "Review storage and clock settings"
      ),
      ordinary_form(session, nil, "backup_create", "", "Create managed backup"),
      ordinary_form(session, nil, "backups", "", "Review managed backups")
    ]
  end

  defp measurement(%{role: :gap, observed_us: time}),
    do: ["<p>Foreground unavailable at ", TaskReview.time(time), ".</p>"]

  defp measurement(%{role: :focus, window: window, observed_us: time}),
    do: [
      "<p>Foreground window ",
      e(String.slice(window, 0, 12)),
      " at ",
      TaskReview.time(time),
      ".</p>"
    ]

  defp measurement(%{role: :invoke, window: window, observed_us: time}),
    do: [
      "<p>Control invoked in window ",
      e(String.slice(window, 0, 12)),
      " at ",
      TaskReview.time(time),
      ". Outcome unknown.</p>"
    ]

  defp measurement(%{role: role, observed_us: time}) when role in [:blocker, :queue_ack] do
    status = if role == :blocker, do: "blocked or failed", else: "queued"
    ["<p>Control reported ", status, " at ", TaskReview.time(time), ".</p>"]
  end

  defp measurement(%{count: count, observed_us: time}),
    do: ["<p>Observed ", e(count), " events through ", TaskReview.time(time), ".</p>"]

  defp recent_observations([_]), do: []

  defp recent_observations(rows) do
    [
      "<details><summary>Recent observations</summary><ol>",
      Enum.map(rows, fn row ->
        [
          "<li>",
          TaskReview.time(row.observed_us),
          " ",
          e(row.role),
          " ",
          e(String.slice(row.window, 0, 12)),
          " (",
          e(row.ref),
          ")</li>"
        ]
      end),
      "</ol></details>"
    ]
  end

  defp model_note(%{model: :not_applicable}), do: []

  defp model_note(row) do
    [
      "<small>Local model ",
      e(row.model),
      " · ",
      e(Enum.join(row.refs ++ row.frame_refs, ", ")),
      "</small>"
    ]
  end

  defp live_summary(session) do
    activity =
      case H.Session.activity(session.token) do
        {:ok, rows} when rows != [] ->
          [
            "<h2>Current activity</h2>",
            Enum.map(rows, fn row ->
              label =
                case row.relation do
                  :retry -> "Possible retry after a blocker. Completion unknown."
                  :queued -> "Queue acknowledged. Completion unknown."
                  :unresolved -> "Insufficient evidence to infer intent."
                end

              [
                measurement(row.measured),
                recent_observations(row.measured.recent),
                "<p>",
                label,
                "</p>",
                model_note(row)
              ]
            end)
          ]

        _ ->
          []
      end

    history =
      case H.Session.history(session.token) do
        {:ok, rows} when rows != [] ->
          [
            ordinary_form(
              session,
              nil,
              "search_editor",
              "<label>Find saved editor words <input name='terms' maxlength='256' required></label>",
              "Search"
            ),
            editor_rows(rows)
          ]

        _ ->
          []
      end

    [working_summary(session), activity, history]
  end

  defp task_actions(session, task) do
    [
      ordinary_form(
        session,
        nil,
        "correct_task",
        hidden("task", task.id) <>
          hidden("revision", task.revision) <>
          "<label>Field <select name='field'><option>objective</option><option>activity</option><option>blocker</option><option>resource</option><option>significance</option><option>disposition</option></select></label>" <>
          input("correction", "Owner correction", 1024),
        "Save correction"
      ),
      for claim <- task.claims, claim.artifact in task.memory_choices do
        ordinary_form(
          session,
          nil,
          "select_memory",
          hidden("task", task.id) <>
            hidden("revision", task.revision) <> hidden("claim", claim.artifact),
          if(claim.field == "resource",
            do: "Select linked passage and label for authorized memory",
            else: "Select " <> claim.field <> " for authorized memory"
          )
        )
      end
    ]
  end

  defp working_summary(session) do
    case H.Session.working(session.token, "desktop") do
      {:ok, view} ->
        [
          ordinary_form(
            session,
            nil,
            "synthesize_answer",
            input("question", "Ask about your work", 1024),
            "Ask Jarvis"
          ),
          TaskReview.measurement(view),
          "<h3>Tasks</h3>",
          Enum.map(view.tasks, fn task ->
            [
              "<details><summary>",
              TaskReview.title(task),
              "</summary>",
              ordinary_form(
                session,
                nil,
                "resume_task",
                hidden("task", task.id) <>
                  "<details><summary>Review an earlier point in time</summary>" <>
                  "<label>Known by admission cut <input name='cut' inputmode='numeric' maxlength='19' placeholder='Latest'></label>" <>
                  "<label>Effective through <input name='through' maxlength='40' placeholder='Now or ISO 8601 with offset'></label></details>",
                "What changed and where should I resume?"
              ),
              TaskReview.claims(task.claims),
              if(task.undated == [],
                do: "",
                else: ["<h4>Undated, unresolved</h4>", TaskReview.claims(task.undated)]
              ),
              TaskReview.questions(task.questions),
              "<details><summary>Revision details</summary><pre>",
              e(JSON.encode!(task.body)),
              "</pre></details>",
              if(view.editable, do: task_actions(session, task), else: []),
              "</details>"
            ]
          end),
          if view.memory_enabled do
            ordinary_form(
              session,
              nil,
              "semantic_answer",
              input("question", "Search selected local memory", 1024),
              "Send query to enrolled local memory service"
            )
          else
            []
          end,
          "<details><summary>Storage and source details</summary>",
          budget_summary(view.budget),
          if(view.memory_enabled, do: "<h3>Memory projection</h3>", else: []),
          Enum.map(view.memory, fn [state, count] ->
            ["<p>", e(state), ": ", e(count), " segments</p>"]
          end),
          "<h3>Retention capacity</h3>",
          Enum.map(view.retention, fn lane ->
            [
              "<p>",
              e(lane.class),
              " holds ",
              e(lane.bytes),
              " of ",
              e(lane.cap),
              " bytes across ",
              e(lane.count),
              " originals. At capacity, ",
              e(lane.mode),
              ". ",
              if(lane.ttl_us,
                do: ["Keep for up to ", e(div(lane.ttl_us, 86_400_000_000)), " days. "],
                else: "Keep until deleted. "
              ),
              storage_outlook(lane),
              "</p>"
            ]
          end),
          "<h3>Source coverage</h3>",
          Enum.map(view.frontiers, fn [source, stream, next, retired] ->
            [
              "<p>",
              e(source),
              "/",
              e(stream),
              " · next ",
              e(next),
              " · retired through ",
              e(retired),
              "</p>"
            ]
          end),
          Enum.map(view.gaps, fn [source, stream, _, _, _, reason, _] ->
            ["<p>Gap: ", e(source), "/", e(stream), " · ", e(reason), "</p>"]
          end),
          "</details>"
        ]

      {:error, :busy} ->
        "<p>Loading current work…</p>"

      _ ->
        []
    end
  end

  defp editor_rows([]), do: "<p>No matching editor originals.</p>"

  defp editor_rows(rows) do
    [
      "<h2>Editor originals</h2>",
      Enum.map(rows, fn row ->
        [
          "<details><summary>",
          e(row.id),
          " · observed ",
          e(row.occurred_us),
          " · recorded ",
          e(row.recorded_us),
          " (UTC µs)</summary><pre>",
          e(row.text),
          "</pre></details>"
        ]
      end)
    ]
  end

  defp restore_losses([]), do: "<p>No new source positions since this backup.</p>"

  defp restore_losses(losses) do
    [
      "<h2>Source positions that will become gaps</h2><ul>",
      Enum.map(losses, fn loss ->
        [
          "<li>",
          e(loss.scope),
          " / ",
          e(loss.source),
          " / ",
          e(loss.stream),
          " from ",
          e(loss.first),
          " through ",
          e(loss.last),
          "</li>"
        ]
      end),
      "</ul><p>These positions will not be imported again automatically.</p>"
    ]
  end

  defp backup_row(session, entry) do
    selection = hidden("backup", entry.backup)

    [
      "<h2>",
      e(entry.backup),
      "</h2><p>",
      e(entry.bytes),
      " bytes</p>",
      case entry.state do
        :stored ->
          ordinary_form(session, nil, "restore_preview", selection, "Preview restore")

        :retiring ->
          "<p>Deletion is incomplete. Review the remaining files before continuing.</p>"

        :pending ->
          "<p>Creation was interrupted. This copy cannot be restored. Review the remaining files or create a new backup.</p>"
      end,
      ordinary_form(session, nil, "retire_preview", selection, "Review deletion")
    ]
  end

  defp resource_options(_, []), do: ""

  defp resource_options(token, _) do
    with %{phase: :armed} <- H.Activity.status(),
         {:ok, %{tasks: tasks}} <- H.Session.working(token, "desktop") do
      Enum.map_join(tasks, fn task ->
        title = IO.iodata_to_binary(TaskReview.title(task))
        ~s(<option value="#{e(task.id)}:#{e(task.revision)}">#{title}</option>)
      end)
    else
      _ -> ""
    end
  end

  defp resource_form(_, _, ""), do: []

  defp resource_form(session, row, options) do
    ordinary_form(
      session,
      nil,
      "link_resource",
      hidden("passage", JSON.encode!([row.id, row.part, row.extent])) <>
        "<label>Task <select required name='selected_task'><option value=''>Choose a task</option>" <>
        options <>
        "</select></label>" <> input("label", "How this passage relates to the task", 1024),
      "Set this passage as the task resource"
    )
  end

  defp ordinary_form(session, project, action, fields, label),
    do:
      form(session, project, action, fields, label)
      |> String.replace("/jarvis?diagnostics=1", "/jarvis")

  defp form(session, project, action, fields, label) do
    "<form method=\"post\" action=\"/jarvis?diagnostics=1\">" <>
      hidden("csrf", session.csrf) <>
      hidden("action", action) <>
      hidden("project", project || "") <> fields <> "<button>#{e(label)}</button></form>"
  end

  defp hidden(name, value),
    do: "<input type=\"hidden\" name=\"#{e(name)}\" value=\"#{e(value)}\">"

  defp input(name, label, max),
    do: "<label>#{e(label)} <input name=\"#{e(name)}\" maxlength=\"#{max}\" required></label>"

  defp e(value), do: Phoenix.HTML.html_escape(to_string(value)) |> Phoenix.HTML.safe_to_string()

  defp respond(%{private: %{jarvis_owner: token}} = conn, status, body) do
    # Recheck after potentially slow checkout, history and inference queries.
    conn = %{conn | private: Map.delete(conn.private, :jarvis_owner)}

    case H.Session.get(token) do
      {:ok, _, _} -> respond(conn, status, body)
      _ -> reconnect(conn)
    end
  end

  defp respond(conn, status, body) do
    conn
    |> security_headers()
    |> put_resp_content_type("text/html")
    |> send_resp(status, [
      "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Jarvis</title><link rel=\"stylesheet\" href=\"/assets/jarvis.css\"><main><h1>Jarvis</h1>",
      body,
      "</main></html>"
    ])
    |> halt()
  end

  defp dispatch_action(params, project, token) do
    if params["action"] in ~w(limits_review limits_confirm backups backup_create retire_preview retire_confirm restore_preview restore_confirm clock_preview clock_confirm exact_answer semantic_answer synthesize_answer search_editor correct_task link_resource select_memory resume_task pause resume forget_preview forget_confirm timeline corpus),
      do: action(params["action"], project, params, token),
      else: {:error, :unsupported_command}
  end
end
