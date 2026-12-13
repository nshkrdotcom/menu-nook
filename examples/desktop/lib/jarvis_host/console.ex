defmodule NookDesktop.JarvisHost.Console do
  @moduledoc "Private ordinary HTTP forms. No private LiveView socket or legacy provider action."
  import Plug.Conn
  alias NookDesktop.JarvisHost, as: H
  alias NookDesktop.JarvisHost.TaskReview
  @server NookDesktop.Jarvis
  @cookie "_nook_jarvis"
  @max_body 16_384

  def init(opts), do: opts

  def call(%{request_path: "/jarvis"} = conn, _) do
    conn = conn |> security_headers() |> fetch_cookies() |> fetch_query_params()

    cond do
      conn.query_params["trace"] == "1" -> trace_response(conn)
      conn.query_params["report"] == "1" -> report_response(conn)
      Process.whereis(H.Session) && Process.whereis(H.ProfileOwner) -> dispatch(conn)
      true -> respond(conn, 503, "<p>Private Jarvis profile unavailable.</p>")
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
  defp report_response(conn) do
    cond do
      not local_read?(conn) ->
        respond(conn, 403, "<p>Work report is available only to the local development host.</p>")

      current_format?() ->
        respond(conn, 403, "<p>Current-format private evidence requires native pairing.</p>")

      Enum.all?(
        [@server, H.Registry, H.Checkout, H.Session, H.Activity],
        &is_pid(Process.whereis(&1))
      ) and
          H.Checkout.status().configured ->
        render_product(conn, nil, "")

      true ->
        conn
        |> put_resp_header("retry-after", "2")
        |> respond(503, "<p>Private Jarvis report is starting or unavailable.</p>")
    end
  rescue
    error ->
      H.Trace.exception(:report_failed, error, __STACKTRACE__, %{
        component: :console,
        stage: :work_report,
        status: :error
      })

      respond(conn, 503, "<p>Private Jarvis report unavailable.</p>")
  catch
    :exit, _ ->
      H.Trace.emit(:report_failed, %{
        component: :console,
        stage: :work_report,
        status: :error,
        reason: :projection_exit
      })

      respond(conn, 503, "<p>Private Jarvis report unavailable.</p>")
  end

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
    conn = fetch_query_params(conn)

    case H.Session.get(conn.req_cookies[@cookie]) do
      {:ok, session, previews} ->
        page(conn, session, previews)

      _ ->
        nonce = H.id()

        conn
        |> put_resp_cookie("_nook_pair", nonce,
          http_only: true,
          same_site: "Strict",
          max_age: 60,
          path: "/jarvis",
          secure: conn.scheme == :https
        )
        |> respond(200, [
          "<h1>Pair Jarvis console</h1><p>Choose Pair Jarvis console in the tray. Enter the code within 60 seconds.</p>",
          "<form method='post' action='/jarvis'><input type='hidden' name='action' value='pair'>",
          "<input type='hidden' name='csrf' value='",
          nonce,
          "'>",
          "<label>Pairing code <input name='code' autocomplete='off' maxlength='32' required></label>",
          "<button>Pair</button></form>"
        ])
    end
  end

  defp post(conn, %{"action" => "pair", "csrf" => csrf, "code" => code} = fields)
       when map_size(fields) == 3 do
    with nonce when is_binary(nonce) <- conn.req_cookies["_nook_pair"],
         true <-
           byte_size(nonce) == 32 and byte_size(csrf) == 32 and
             Plug.Crypto.secure_compare(nonce, csrf),
         {:ok, session} <- H.Session.pair(code) do
      conn
      |> delete_resp_cookie("_nook_pair", path: "/jarvis")
      |> put_resp_cookie(@cookie, session.token,
        http_only: true,
        same_site: "Strict",
        max_age: 1800,
        path: "/jarvis",
        secure: conn.scheme == :https
      )
      |> page(session, %{})
    else
      _ -> respond(conn, 403, "<p>Pairing failed. Request a fresh code from the tray.</p>")
    end
  end

  defp post(conn, params) do
    token = conn.req_cookies[@cookie]

    with {:ok, session, _} <- H.Session.get(token),
         csrf when is_binary(csrf) <- params["csrf"],
         true <-
           byte_size(csrf) == byte_size(session.csrf) and
             Plug.Crypto.secure_compare(csrf, session.csrf) do
      if params["action"] == "logout" do
        H.Session.revoke(token)
        conn |> delete_resp_cookie(@cookie, path: "/jarvis") |> redirect_to(nil)
      else
        dispatch(conn, params, session, token)
      end
    else
      _ ->
        respond(
          conn,
          403,
          "<p>Session or CSRF check failed. Reopen the console from the tray.</p>"
        )
    end
  end

  defp dispatch(conn, params, session, token) do
    project = params["project"]

    outcome =
      dispatch_action(params, project, token)

    conn = put_private(conn, :jarvis_owner, token)

    action_response(outcome, conn, session, token, project)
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
      "<p>Changes apply to the whole profile. They do not grant source access or change retention periods. Saving reopens the profile with recording stopped. Pair again to review the new revision.</p>",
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
      "</p><p>Restoring removes post-backup history. Source checkpoints and protected restrictions stay in effect. The profile will reopen with recording stopped. Confirm the expiry clock first.</p>",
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
    respond(conn, 200, [
      "<h1>Profile update committed</h1><p>The profile must reopen disarmed and verify its selected journal and settings. Pair again to check its state.</p><a href='/jarvis'>Back</a>"
    ])
  end

  defp action_response({:clock_preview, preview}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Confirm expiry clock</h1><p>Candidate UTC ",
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

  defp action_response({:timeline, timeline}, conn, session, _token, _project) do
    respond(conn, 200, [
      "<h1>Recent authorized timeline</h1><p>Cut ",
      e(timeline.cut),
      " · omitted ",
      e(timeline.omitted),
      "</p>",
      Enum.map(timeline.entries, fn row ->
        ["<p>", e(row.id), " · ", e(row.kind), " · ", e(row.occurred_us), " µs</p>"]
      end),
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

  defp action("enroll", _, %{"path" => path}, _) do
    with {:ok, id, disposition} <- H.Registry.enroll(path) do
      case Jarvis.enroll_project(@server, id) do
        :ok ->
          {:ok, id, "Checkout enrolled. Standing content authorization is separate."}

        error ->
          discard_new_project(disposition, id)
          error
      end
    end
  end

  defp action("forget_preview", _, %{"original" => original}, token) do
    case H.Session.forget_preview(token, original) do
      {:ok, preview} -> {:forget_preview, preview}
      error -> error
    end
  end

  defp action("forget_confirm", _, %{"forget_id" => id}, token),
    do: H.Session.forget_confirm(token, id)

  defp action("timeline", _, params, token) do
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
           H.Session.timeline(token, "desktop", %{from_us: from, until_us: until, cursor: cursor}) do
      {:timeline, Map.merge(timeline, %{from_us: from, until_us: until})}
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

  defp action("ask_work", _, %{"question" => question}, token) do
    case Jarvis.ask_work(@server, question, token) do
      {:ok, id} -> {:work_answer, id}
      error -> error
    end
  end

  defp action("correct_work", project, %{"record" => id, "correction" => correction}, _),
    do: Jarvis.correct_work(@server, project, id, correction)

  defp action("pin", id, _, _), do: H.Activity.pin(id)
  defp action("clear_pin", _, _, _), do: H.Activity.pin(nil)
  defp action("pause", _, _, _), do: H.Activity.pause()
  defp action("resume", _, _, _), do: H.Activity.resume()

  defp action("forget", id, %{"forget_id" => id}, _) do
    # Disable the durable host mapping first, then forget portable data. A
    # pending deletion is reconciled before the private runtime starts again.
    with true <- id in H.Registry.ids(),
         :ok <- H.Activity.pause(),
         :ok <- H.Activity.pin(nil),
         :ok <- H.Registry.mark_forget(id),
         :ok <- Jarvis.forget_project(@server, id),
         :ok <- H.Registry.remove(id) do
      {:ok, nil, "Project forgotten. Host remains paused."}
    else
      _ -> {:error, :forget_incomplete}
    end
  end

  defp action("scan", id, _, _) do
    operation = H.id()

    with true <- id in H.Registry.ids(),
         {:ok, _} <- Jarvis.scan(@server, operation, id),
         do: {:ok, id, "Scan submitted: #{operation}"}
  end

  defp action("model", _, %{"model" => model}, _),
    do: H.Activity.model(if(model == "", do: nil, else: model))

  defp action("auto_review", _, %{"enabled" => value}, _) when value in ["0", "1"],
    do: H.Activity.automatic(value == "1")

  defp action("checkout_permission", id, %{"enabled" => enabled} = params, _)
       when enabled in ["0", "1"] do
    if Enum.sort(Map.keys(params)) == Enum.sort(~w(csrf action project enabled)),
      do: H.Checkout.grant(id, enabled == "1"),
      else: {:error, :invalid_request}
  end

  defp action("note", id, %{"note" => note}, _), do: H.Activity.note(id, note)

  defp action("brief", id, params, _) do
    note = Map.get(params, "note", "")

    with {:ok, job} <- H.Activity.review(id, if(String.trim(note) == "", do: nil, else: note)),
         do:
           {:ok, id,
            "Review reserved: #{job["id"] || "existing"}. Refresh for its current status."}
  end

  defp action(
         "review_checkpoint",
         id,
         %{"operation" => op, "revision" => revision, "note" => text} = params,
         token
       ) do
    status = H.Activity.status()

    with true <-
           Enum.sort(Map.keys(params)) ==
             Enum.sort(~w(csrf action project operation revision note)),
         true <-
           status.pin == id and status.live and not status.host_paused and
             not status.transport_paused,
         {:ok, preview} <- Jarvis.prepare_review_checkpoint(@server, op, id, revision, text) do
      if Map.get(preview, :already_submitted),
        do: {:ok, id, "Already submitted; see receipt #{op}."},
        else: H.Session.remember(token, preview)
    else
      {:error, _} = error -> error
      _ -> {:error, :review_requires_armed_pin}
    end
  end

  defp action("forget_session", id, %{"session_id" => session_id}, _),
    do: Jarvis.forget_session(@server, id, session_id)

  defp action("checkpoint", id, %{"note" => text}, token),
    do: prepare(token, "checkpoint.save", %{"project_id" => id, "text" => text})

  defp action("reminder", id, params, token) do
    with {:ok, args} <- reminder(id, params), do: prepare(token, "reminder.create", args)
  end

  defp action(action, id, params, token) when action in ["draft", "edit", "simulate"] do
    with {:ok, args} <- reminder(id, params),
         %{"note" => text} <- params do
      recipe = %{
        "title" => "Wrap up",
        "steps" => [
          %{"capability" => "project.scan", "version" => 1, "args" => %{"project_id" => id}},
          %{
            "capability" => "checkpoint.save",
            "version" => 1,
            "args" => %{"project_id" => id, "text" => text}
          },
          %{"capability" => "reminder.create", "version" => 1, "args" => args},
          %{"capability" => "project.verify", "version" => 0, "args" => %{"project_id" => id}}
        ]
      }

      case action do
        "simulate" ->
          simulate_recipe(id, recipe)

        "draft" ->
          prepare(token, "workflow.draft", %{"project_id" => id, "recipe" => recipe})

        "edit" ->
          prepare_edit(params, recipe, token)
      end
    else
      _ -> {:error, :invalid_recipe}
    end
  end

  defp action("run", _, params, token) do
    with {revision, ""} <- Integer.parse(params["revision"] || ""),
         {:ok, p} <- Jarvis.prepare_workflow(@server, H.id(), params["workflow"], revision),
         do: H.Session.remember(token, p)
  end

  defp action(action, id, %{"operation" => op, "digest" => digest}, token)
       when action in ["confirm", "deny"] do
    case H.Session.decide(token, op, digest, action == "confirm") do
      {:ok, _} -> {:ok, id, "Confirmed operation: #{op}. Check the matching job receipt."}
      :ok -> :ok
      error -> error
    end
  end

  defp action(_, _, _, _), do: {:error, :unknown_action}

  defp prepare(token, capability, args) do
    with {:ok, preview} <- Jarvis.prepare(@server, H.id(), capability, 1, args),
         do: H.Session.remember(token, preview)
  end

  @doc "Require an explicit numeric offset (or Z); no implicit ambiguous civil time."
  def reminder(id, %{"due" => due, "label" => label})
      when is_binary(due) and byte_size(due) <= 40 do
    with true <- Regex.match?(~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(Z|[+-]\d{2}:\d{2})\z/, due),
         {:ok, utc, _offset} <- DateTime.from_iso8601(due),
         ms = DateTime.to_unix(utc, :millisecond),
         true <- ms > System.system_time(:millisecond) do
      zone = if String.ends_with?(due, "Z"), do: "UTC", else: "UTC" <> String.slice(due, -6, 6)
      {:ok, %{"project_id" => id, "label" => label, "due_at_ms" => ms, "timezone" => zone}}
    else
      _ -> {:error, :explicit_future_offset_required}
    end
  end

  def reminder(_, _), do: {:error, :explicit_future_offset_required}

  defp page(conn, session, previews, project \\ nil, notice \\ "") do
    # Do not render any private projection after expiry or session rotation.
    case H.Session.get(session.token) do
      {:ok, _, _} ->
        conn
        |> put_private(:jarvis_owner, session.token)
        |> render_page(session, previews, project, notice)

      _ ->
        respond(conn, 401, "<p>Session expired. Reload the console.</p>")
    end
  end

  defp render_page(conn, session, previews, project, notice) do
    conn = fetch_query_params(conn)

    cond do
      current_format?() ->
        render_retained(conn, session, notice)

      conn.query_params["diagnostics"] == "1" or map_size(previews) > 0 ->
        render_diagnostics(conn, session, previews, project, notice)

      is_binary(conn.query_params["evidence"]) ->
        render_original(conn, session)

      is_binary(conn.query_params["memory"]) ->
        render_memory(conn, session)

      true ->
        render_product(conn, session, notice)
    end
  end

  defp current_format? do
    is_pid(Process.whereis(H.ProfileOwner)) and H.ProfileOwner.current_format?()
  end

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

  defp render_retained(conn, session, notice) do
    status = H.Activity.status()

    body = [
      "<p>Private retained journal. Recording is authorized only by the native tray.</p><p>",
      e(notice),
      "</p>",
      "<p>Gate: ",
      e(status.phase),
      " · ",
      if(status.persistence_pending, do: "disarm persistence pending", else: "no pending disarm"),
      "</p><p>",
      e(intake_summary(status)),
      "</p>",
      if(status.phase == :armed,
        do: live_summary(session),
        else: [
          "<p>Recording is closed. Saved reads require their own grants.</p>",
          working_summary(session)
        ]
      ),
      ordinary_form(session, nil, "pause", "", "Stop recording"),
      ordinary_form(session, nil, "resume", "", "Allow a new native arm"),
      ordinary_form(session, nil, "clock_preview", "", "Preview expiry clock (stopped only)"),
      ordinary_form(session, nil, "timeline", "", "Recent authorized timeline"),
      ordinary_form(
        session,
        nil,
        "forget_preview",
        input("original", "Original ID (stopped only)", 32),
        "Preview local restriction"
      ),
      ordinary_form(
        session,
        nil,
        "limits_review",
        "",
        "Review storage and clock settings (stopped only)"
      ),
      ordinary_form(session, nil, "backup_create", "", "Create managed backup (stopped only)"),
      ordinary_form(session, nil, "backups", "", "Review managed backups (stopped only)"),
      "<p><a href='/jarvis'>Refresh</a></p>"
    ]

    respond(conn, 200, body)
  end

  defp render_product(conn, session, notice) do
    status = H.Checkout.status()
    entries = H.Product.entries()
    body = Enum.map(entries, &product_entry(&1, session, status))

    description =
      product_message(status, entries)

    controls =
      if session do
        form =
          if status.paused,
            do: form(session, nil, "resume", "", "Resume Jarvis"),
            else: form(session, nil, "pause", "", "Pause Jarvis")

        String.replace(form, "/jarvis?diagnostics=1", "/jarvis")
      else
        ""
      end

    page_body = [
      "<p>Private profile. Local work understanding.</p><p>",
      e(notice),
      "</p><p>",
      e(description),
      "</p>",
      if(session && not status.paused, do: ask_panel(conn, session), else: []),
      if(session, do: live_summary(session), else: []),
      "<h2>Recent work</h2>",
      body,
      "<p>Interpretations describe observed changes, not verified test results or established intent.</p>",
      controls,
      if(session,
        do:
          ordinary_form(
            session,
            nil,
            "clock_preview",
            "",
            "Preview expiry clock (recording must be stopped)"
          ),
        else: []
      ),
      "<p><a href=\"/jarvis\">Refresh understanding</a> | <a href=\"/jarvis?diagnostics=1\">Settings and diagnostics</a></p>"
    ]

    respond(conn, 200, page_body)
  end

  defp product_entry(entry, session, status) do
    state = if entry.records == [], do: "learning", else: "accepted"

    records =
      if session,
        do: Enum.map(entry.records, &product_record(&1, entry.id, session, status)),
        else: []

    scan = if is_nil(entry.status), do: "pending", else: "settled"
    progress = H.Product.progress(entry)

    [
      "<article class=\"jarvis-work-result\" data-state=\"",
      state,
      "\" data-scan=\"",
      scan,
      "\" data-history=\"",
      progress.history,
      "\" data-tip=\"",
      progress.tip,
      "\" data-working=\"",
      progress.working,
      "\"><h2>",
      e(if(session, do: entry.label, else: "Checkout")),
      "</h2><p>",
      e(H.Product.message(entry)),
      "</p><p>",
      e(H.Product.position_message(entry)),
      "</p><p>",
      e(H.Product.target_status_message(entry)),
      "</p><p>Trace project: ",
      e(entry.id),
      "</p>",
      if(session && not status.paused,
        do: [
          "<p><a href=\"/jarvis?memory=",
          e(entry.id),
          "\">Browse work memory and resource threads</a></p>"
        ],
        else: []
      ),
      if(entry.reconciliation,
        do: [
          "<p>History realignments: ",
          e(entry.reconciliation["count"]),
          "; prior evidence retained. Retained gap repair is reported separately.</p>"
        ],
        else: []
      ),
      records,
      "</article>"
    ]
  end

  defp product_record(row, project_id, session, status) do
    summary = row["result"]["summary"]["text"]

    [
      "<section><p class=\"jarvis-summary\">",
      e(summary),
      "</p><p>",
      e(H.Product.coverage(row)),
      "</p>",
      if(row["user_correction"],
        do: ["<p>User correction: ", e(row["user_correction"]["text"]), "</p>"],
        else: []
      ),
      if(session && not status.paused,
        do: correction_form(session, project_id, row["id"]),
        else: []
      ),
      "</section>"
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
                "</p><small>Local model ",
                e(row.model),
                " · ",
                e(Enum.join(row.refs ++ row.frame_refs, ", ")),
                "</small>"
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
          ordinary_form(
            session,
            nil,
            "exact_answer",
            input("question", "Find original evidence", 1024),
            "Find evidence"
          ),
          ordinary_form(
            session,
            nil,
            "synthesize_answer",
            input("question", "Ask about authorized evidence", 1024),
            "Synthesize with enrolled local model"
          ),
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
          budget_summary(view.budget),
          if(view.memory_enabled, do: "<h3>Memory projection</h3>", else: []),
          Enum.map(view.memory, fn [state, count] ->
            ["<p>", e(state), ": ", e(count), " segments</p>"]
          end),
          "<h3>Interpretation coverage</h3>",
          Enum.map(view.units, fn [state, count, members] ->
            ["<p>", e(state), ": ", e(count), " units / ", e(members), " observations</p>"]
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
          end)
        ]

      {:error, :busy} ->
        "<p>Private journal busy; refresh for current work.</p>"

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

  defp correction_form(session, project, record) do
    ordinary_form(
      session,
      project,
      "correct_work",
      hidden("record", record) <> input("correction", "Correct this interpretation", 512),
      "Retain my correction"
    )
  end

  defp ask_panel(conn, session) do
    answer =
      case conn.query_params["answer"] do
        id when is_binary(id) ->
          case Jarvis.work_answer(@server, id, session.token) do
            {:ok, %{"status" => "pending"}} ->
              [
                "<p>Question is being answered by your local model. <a href=\"/jarvis?answer=",
                e(id),
                "\">Refresh answer</a></p>"
              ]

            {:ok, value} ->
              [
                "<h3>Answer</h3><p>",
                e(value["basis"]),
                "</p><pre>",
                e(value["answer"]),
                "</pre>",
                Enum.map(value["citations"], fn row ->
                  [
                    "<p>[",
                    e(row["ref"]),
                    "] <a href=\"/jarvis?project=",
                    e(row["project_id"]),
                    "&amp;evidence=",
                    e(row["id"]),
                    "\">",
                    e(row["label"]),
                    " — ",
                    e(row["representation"]),
                    "</a></p>"
                  ]
                end)
              ]

            _ ->
              "<p>That answer is unavailable or its authority changed.</p>"
          end

        _ ->
          []
      end

    [
      "<h2>Ask Jarvis about your work</h2><p>Searches authorized retained observations across projects. Dates refer to UTC observation times. The local model cannot run commands.</p>",
      ordinary_form(
        session,
        nil,
        "ask_work",
        input("question", "Question or follow-up", 1024),
        "Ask"
      ),
      answer
    ]
  end

  defp render_original(conn, _session) do
    project = conn.query_params["project"]

    case Jarvis.work_evidence(@server, project, conn.query_params["evidence"]) do
      {:ok, row} ->
        data = row["data"]

        respond(conn, 200, [
          "<h2>Retained original observation</h2><p>",
          e(data["label"]),
          " | ",
          e(data["representation"]),
          " | observed ",
          e(DateTime.from_unix!(row["observed_at_ms"], :millisecond) |> DateTime.to_iso8601()),
          " | commit ",
          e(data["commit"] || "working observation"),
          "</p><p>Complete sampled text: ",
          e(data["complete"] == true),
          "</p><pre>",
          e(data["text"]),
          "</pre><p><a href=\"/jarvis\">Back to Jarvis</a></p>"
        ])

      _ ->
        respond(conn, 404, "<p>Original evidence unavailable in the authorized scope.</p>")
    end
  end

  defp render_memory(conn, session) do
    project = conn.query_params["memory"]
    term = conn.query_params["q"] || ""
    kind = if conn.query_params["kind"] == "interpretation", do: "interpretation", else: "work"

    before =
      history_cursor(conn)

    with {:ok, page} <-
           Jarvis.memory_page(@server, project, kind: kind, term: term, before: before, limit: 20),
         {:ok, threads} <- Jarvis.work_threads(@server, project) do
      rows =
        Enum.map(page["records"], fn row ->
          memory_details(kind, project, row, session)
        end)

      more =
        case page["next"] do
          {at, id} ->
            [
              "<p><a href=\"/jarvis?",
              e(
                URI.encode_query(%{
                  "memory" => project,
                  "q" => term,
                  "kind" => kind,
                  "before" => at,
                  "before_id" => id
                })
              ),
              "\">Earlier records</a></p>"
            ]

          _ ->
            []
        end

      respond(conn, 200, [
        "<h2>Longitudinal work memory</h2><p><a href=\"/jarvis\">Back to Jarvis</a></p>",
        "<form method=\"get\" action=\"/jarvis\">",
        hidden("memory", project),
        "<label>Search retained history <input name=\"q\" maxlength=\"128\" value=\"",
        e(term),
        "\"></label><select name=\"kind\"><option value=\"work\">Original observations</option><option value=\"interpretation\"",
        if(kind == "interpretation", do: " selected", else: ""),
        ">Interpretations</option></select><button>Search</button></form>",
        "<h3>Recent resource threads</h3>",
        Enum.map(threads["threads"], fn thread ->
          [
            "<p><a href=\"/jarvis?",
            e(URI.encode_query(%{"memory" => project, "q" => thread["label"]})),
            "\">",
            e(thread["label"]),
            "</a> — ",
            e(thread["state"]),
            " (",
            e(thread["observations"]),
            " retained observations)</p>"
          ]
        end),
        "<h3>Evidence gaps and follow-up receipts</h3>",
        Enum.map(get_in(threads, ["investigations", "questions"]) || [], fn question ->
          [
            "<section><p>",
            e(question["label"]),
            ": ",
            e(question["question"]),
            " — ",
            e(question["status"]),
            "</p><p>",
            e(question["reason"] || ""),
            " <a href=\"/jarvis?project=",
            e(project),
            "&amp;evidence=",
            e(question["anchor"]),
            "\">Original observation</a></p>",
            Enum.map(question["evidence_ids"], fn id ->
              [
                "<p><a href=\"/jarvis?project=",
                e(project),
                "&amp;evidence=",
                e(id),
                "\">Follow-up fragment</a></p>"
              ]
            end),
            "</section>"
          ]
        end),
        "<h3>Matching records</h3>",
        rows,
        more
      ])
    else
      _ -> respond(conn, 403, "<p>Work memory unavailable in the current authorization.</p>")
    end
  end

  defp render_diagnostics(conn, session, previews, project, notice) do
    projects = H.Registry.projects()
    status = H.Activity.status()

    selected =
      project ||
        if(is_struct(conn.query_params, Plug.Conn.Unfetched),
          do: nil,
          else: conn.query_params["project"]
        ) || status.pin || Map.keys(projects) |> Enum.sort() |> List.first()

    selected = if Map.has_key?(projects, selected), do: selected, else: nil

    navigation =
      Enum.map(projects, fn {id, path} ->
        "<li><a href=\"/jarvis?diagnostics=1&amp;project=#{e(id)}\">#{e(Path.basename(path))} (#{e(id)})</a></li>"
      end)

    health = Jarvis.snapshot(@server) |> Map.take([:mode, :durable?, :storage_ok?, :routes])

    project_body =
      if selected,
        do:
          project_view(
            session,
            selected,
            status,
            if(is_struct(conn.query_params, Plug.Conn.Unfetched),
              do: nil,
              else: conn.query_params["review"]
            )
          ),
        else: "<p>No selected project.</p>"

    approval =
      Enum.map(previews, fn {id, preview} ->
        due =
          preview.body
          |> due_times()
          |> Enum.map(fn ms -> DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601() end)

        hidden = hidden("operation", id) <> hidden("digest", preview.digest)

        "<section><h3>Exact approval (expires in at most 60 seconds)</h3>" <>
          pre(preview.body) <>
          "<p>UTC instant(s): #{e(Enum.join(due, ", "))}</p>" <>
          form(session, selected, "confirm", hidden, "Confirm exact action") <>
          form(session, selected, "deny", hidden, "Deny") <> "</section>"
      end)

    body = [
      "<h2>Private profile</h2><p>Keep legacy raw diagnostic capture paused while entering private content. Opening Jarvis from the tray pauses capture.</p><p>",
      e(notice),
      "</p>",
      pre(health),
      pre(status),
      "<p><a href=\"/jarvis?diagnostics=1#{if selected, do: "&amp;project=" <> e(selected), else: ""}\">Refresh receipts</a> | <a href=\"/jarvis\">Recent work</a></p>",
      form(session, selected, "pause", "", "Pause host"),
      form(session, selected, "resume", "", "Resume host"),
      form(session, selected, "logout", "", "End browser session"),
      "<h2>Projects</h2><ul>",
      navigation,
      "</ul>",
      form(
        session,
        nil,
        "enroll",
        input("path", "Absolute local checkout root", 2048),
        "Enroll checkout"
      ),
      settings_panel(session, selected, status),
      project_body,
      "<h2>Pending approvals</h2>",
      approval
    ]

    respond(conn, 200, body)
  end

  defp due_times(value) when is_map(value),
    do:
      Enum.flat_map(value, fn {k, v} ->
        if k == "due_at_ms" and is_integer(v), do: [v], else: due_times(v)
      end)

  defp due_times(value) when is_list(value), do: Enum.flat_map(value, &due_times/1)
  defp due_times(_), do: []

  defp settings_panel(session, id, status) do
    options = [{"", "Deterministic only"} | Enum.map(status.routes, &{&1["model"], &1["model"]})]

    select =
      Enum.map_join(options, "", fn {model, label} ->
        ~s(<option value="#{e(model)}"#{if model == (status.model || ""), do: " selected", else: ""}>#{e(label)}</option>)
      end)

    [
      "<h2>Review preferences</h2><p>Choose a local model or deterministic-only. Authorized checkout cognition is independent of desktop activity, pinning and automatic session reviews.</p>",
      form(
        session,
        id,
        "model",
        ~s(<label>Local model <select name="model">#{select}</select></label>),
        "Save model"
      ),
      form(
        session,
        id,
        "auto_review",
        hidden("enabled", if(status.auto_review, do: "0", else: "1")),
        if(status.auto_review, do: "Disable automatic reviews", else: "Enable automatic reviews")
      )
    ]
  end

  defp review_panel(session, id, status, expected) do
    card =
      review_card(id)

    rows =
      case Jarvis.review_history(@server, id) do
        {:ok, value} -> value
        _ -> []
      end

    armed =
      live_project?(status, id)

    changed = is_binary(expected) and expected != card["revision"]

    save =
      if armed and not changed and card["scope"] do
        form(
          session,
          id,
          "review_checkpoint",
          hidden("revision", card["revision"]) <>
            hidden("operation", H.id()) <>
            ~s(<label>Edit checkpoint <textarea name="note" maxlength="2048" required>#{e(H.Card.draft(card))}</textarea></label>),
          "Preview exact checkpoint"
        )
      else
        "<p>Refresh the current card and arm the pinned project to save a review checkpoint.</p>"
      end

    note =
      ~s|<label>Optional note (volatile, 1024 bytes) <textarea name="note" maxlength="1024"></textarea></label>|

    [
      "<h3>Pick up where you left off</h3>",
      if(changed,
        do: "<p>The tray card revision changed; refresh and review the current evidence.</p>",
        else: ""
      ),
      "<pre>",
      e(H.Card.text(card)),
      "</pre><details><summary>Review scope and evidence</summary>",
      pre(card["scope"]),
      pre(card["evidence"]),
      "</details>",
      save,
      form(session, id, "note", note, "Retain note for legacy manual review"),
      form(session, id, "brief", note, "Refresh review manually"),
      "<h3>Session history (last 12)</h3>",
      pre(Enum.take(rows, 12)),
      form(
        session,
        id,
        "forget_session",
        input("session_id", "Closed session ID to forget", 64),
        "Forget session"
      )
    ]
  end

  defp checkout_permission_panel(session, id) do
    allowed = id in H.Registry.checkout_policy().projects

    [
      "<h3>Standing checkout access</h3><p>Allow bounded local changed and committed text observation, retention and local interpretation for this checkout. This does not authorize arbitrary commands or other resources.</p>",
      form(
        session,
        id,
        "checkout_permission",
        hidden("enabled", if(allowed, do: "0", else: "1")),
        if(allowed, do: "Revoke checkout access", else: "Authorize checkout access")
      )
    ]
  end

  defp world_panel(id, status) do
    heading =
      "<h3>Continuous world model</h3><p>Model commentary is not verified fact, progress or authority. Authorized checkout changes trigger interpretation independently of desktop activity. Refresh to inspect; this does not start cognition.</p>"

    case H.Activity.world(id) do
      {:ok, view} ->
        rows = Enum.take(view["interpretations"], 8)

        [
          heading,
          pre(
            Map.take(status, [
              :background_route,
              :background_error,
              :work_status,
              :foreground_application
            ])
          ),
          "<h4>Latest local interpretation</h4><pre>",
          e(H.Card.world_text(view)),
          "</pre>",
          "<details><summary>Recent interpretations and original evidence</summary>",
          pre(rows),
          "</details>",
          "<details><summary>Current facts and activity evidence</summary>",
          pre(view["assertions"]),
          pre(Enum.take(view["evidence"], 16)),
          "</details>",
          "<details><summary>Open questions and task context</summary>",
          pre(view["questions"]),
          pre(view["task_resume"]),
          "</details>"
        ]

      {:error, reason} ->
        [
          heading,
          "<p>World frame unavailable: ",
          e(inspect(reason)),
          ". Check global pause, storage and project enrollment.</p>"
        ]
    end
  end

  defp project_view(session, id, status, expected) do
    recall =
      recall_project(id)

    jobs =
      case Jarvis.list(@server, "jobs", id) do
        {:ok, records} -> records |> Enum.sort_by(& &1["created_at_ms"], :desc) |> Enum.take(12)
        _ -> []
      end

    job_views =
      Enum.map(jobs, fn j ->
        case Jarvis.job(@server, j["id"]) do
          {:ok, detail} ->
            [
              "<h4>",
              e(j["id"]),
              "</h4>",
              pre(Map.drop(detail, [:result])),
              "<p>Model commentary (not facts or authority):</p>",
              pre(detail.result)
            ]

          _ ->
            []
        end
      end)

    reminders =
      case Jarvis.list(@server, "reminders", id) do
        {:ok, rs} -> rs
        _ -> []
      end

    workflows =
      case Jarvis.list(@server, "workflows", id) do
        {:ok, ws} -> ws
        _ -> []
      end

    note =
      "<label>Checkpoint note <textarea name=\"note\" maxlength=\"2048\" required></textarea></label>"

    reminder_fields =
      input("label", "Reminder label", 256) <>
        input("due", "Local ISO time with explicit offset (e.g. 2030-01-01T09:00:00-10:00)", 40)

    workflow_fields =
      input("workflow", "Existing workflow ID", 64) <> input("revision", "Current revision", 2)

    [
      "<h2>Selected project</h2><p>",
      e(id),
      "</p>",
      form(session, id, "pin", "", "Pin project"),
      form(session, id, "clear_pin", "", "Clear pin"),
      form(session, id, "scan", "", "Scan actual checkout"),
      checkout_permission_panel(session, id),
      world_panel(id, status),
      review_panel(session, id, status, expected),
      "<h3>Authoritative facts / focus / checkpoint</h3><p>Absent scan facts are not zero. Stale facts are marked by the runtime.</p>",
      pre(recall),
      form(session, id, "checkpoint", note, "Preview checkpoint"),
      "<h3>Reminder inbox (durable)</h3>",
      pre(reminders),
      "<p>Enter an explicit UTC offset for the selected civil time. Ambiguous DST times need a chosen offset; named-zone validation is not provided.</p>",
      form(session, id, "reminder", reminder_fields, "Preview reminder"),
      "<h3>Wrap-up recipes</h3><p>Verification step is simulation-only, including in a manual run.</p>",
      pre(workflows),
      form(session, id, "simulate", note <> reminder_fields, "Simulate without effects"),
      form(session, id, "draft", note <> reminder_fields, "Preview draft save"),
      form(
        session,
        id,
        "edit",
        workflow_fields <> note <> reminder_fields,
        "Preview revision edit"
      ),
      form(session, id, "run", workflow_fields, "Preview manual run"),
      "<h3>Recent correlated jobs</h3>",
      job_views,
      "<h3>Forget project</h3><p>Pauses the host and deletes private project records and mapping. Type the exact project ID to confirm.</p>",
      form(session, id, "forget", input("forget_id", "Project ID", 64), "Forget project")
    ]
  end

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

  defp pre(value),
    do:
      "<pre>" <> e(inspect(value, limit: 200, printable_limit: 16_384, pretty: true)) <> "</pre>"

  defp e(value), do: Phoenix.HTML.html_escape(to_string(value)) |> Phoenix.HTML.safe_to_string()

  defp redirect_to(conn, _),
    do: conn |> put_resp_header("location", "/jarvis") |> send_resp(303, "") |> halt()

  defp respond(%{private: %{jarvis_owner: token}} = conn, status, body) do
    # Recheck after potentially slow checkout, history and inference queries.
    conn = %{conn | private: Map.delete(conn.private, :jarvis_owner)}

    case H.Session.get(token) do
      {:ok, _, _} -> respond(conn, status, body)
      _ -> respond(conn, 401, "<p>Pair the console again.</p>")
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
    if current_format?() and
         params["action"] not in ~w(limits_review limits_confirm backups backup_create retire_preview retire_confirm restore_preview restore_confirm clock_preview clock_confirm exact_answer semantic_answer synthesize_answer search_editor correct_task link_resource select_memory resume_task pause resume forget_preview forget_confirm timeline),
       do: {:error, :unsupported_command},
       else:
         if(
           params["action"] in [
             "scan",
             "brief",
             "pin",
             "checkpoint",
             "reminder",
             "draft",
             "edit",
             "simulate",
             "run",
             "forget",
             "note",
             "review_checkpoint",
             "forget_session",
             "checkout_permission"
           ] and project not in H.Registry.ids(),
           do: {:error, :unknown_project},
           else: action(params["action"], project, params, token)
         )
  end

  defp discard_new_project(disposition, id) do
    if disposition == :new, do: H.Registry.remove(id)
  end

  defp prepare_edit(params, recipe, token) do
    with {revision, ""} <- Integer.parse(params["revision"] || ""),
         {:ok, preview} <-
           Jarvis.prepare_edit(@server, H.id(), params["workflow"], revision, recipe),
         do: H.Session.remember(token, preview)
  end

  defp product_message(status, entries) do
    cond do
      status.paused ->
        "Jarvis is paused. No automatic checkout learning."

      entries == [] ->
        "No checkout has authorized automatic content learning."

      true ->
        "Jarvis learns from authorized committed and working changes independently of desktop activity."
    end
  end

  defp memory_details(kind, project, row, session) do
    if kind == "work" do
      [
        "<section><p><a href=\"/jarvis?project=",
        e(project),
        "&amp;evidence=",
        e(row["id"]),
        "\">",
        e(row["data"]["label"]),
        "</a> — ",
        e(row["data"]["representation"]),
        "</p><p>",
        e(row["data"]["commit"] || "working observation"),
        "</p></section>"
      ]
    else
      summary = get_in(row, ["result", "summary", "text"]) || row["reason"] || row["status"]

      [
        "<section><p>",
        e(summary),
        "</p><p>",
        e(row["status"]),
        "</p>",
        if(row["user_correction"],
          do: ["<p>User correction: ", e(row["user_correction"]["text"]), "</p>"],
          else: []
        ),
        "<p><a href=\"/jarvis?project=",
        e(project),
        "&amp;evidence=",
        e(row["context"]["anchor_id"]),
        "\">Original anchor</a></p>",
        if(row["status"] == "accepted",
          do: correction_form(session, project, row["id"]),
          else: []
        ),
        "</section>"
      ]
    end
  end

  defp live_project?(status, id) do
    status.pin == id and status.live and not status.host_paused and not status.transport_paused
  end

  defp recall_project(id) do
    case Jarvis.recall(@server, id) do
      {:ok, value} -> value
      _ -> %{}
    end
  end

  defp simulate_recipe(id, recipe) do
    with {:ok, result} <- Jarvis.simulate_workflow(@server, id, recipe),
         do: {:ok, id, "SIMULATION ONLY (no effects): " <> inspect(result, limit: 100)}
  end

  defp history_cursor(conn) do
    case {conn.query_params["before"], conn.query_params["before_id"]} do
      {at, id} when is_binary(at) and is_binary(id) ->
        case Integer.parse(at) do
          {ms, ""} -> {ms, id}
          _ -> :invalid
        end

      _ ->
        nil
    end
  end

  defp review_card(id) do
    case Jarvis.review_card(@server, id) do
      {:ok, value} -> value
      _ -> %{}
    end
  end
end
