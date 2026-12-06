defmodule NookDesktop.JarvisHost.Console do
  @moduledoc "Private ordinary HTTP forms. No private LiveView socket or legacy provider action."
  import Plug.Conn
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}
  @server NookDesktop.Jarvis
  @cookie "_nook_jarvis"
  @max_body 16_384

  def init(opts), do: opts
  def call(%{request_path: "/jarvis"} = conn, _) do
    conn = conn |> security_headers() |> fetch_cookies()

    if Process.whereis(H.Session) && Process.whereis(@server) do
      dispatch(conn)
    else
      respond(conn, 503, "<p>Private Jarvis profile unavailable.</p>")
    end
  rescue
    _ -> respond(conn, 503, "<p>Private operation unavailable. Refresh and check the operation receipt before retrying.</p>")
  catch
    :exit, _ -> respond(conn, 503, "<p>Private operation unavailable. Check the operation receipt before retrying.</p>")
  end
  def call(conn, _), do: conn

  defp security_headers(conn) do
    conn |> put_resp_header("cache-control", "no-store, max-age=0")
      |> put_resp_header("referrer-policy", "no-referrer")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("x-frame-options", "DENY")
      |> put_resp_header("content-security-policy", "default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; style-src 'self'")
  end

  def same_origin?(conn) do
    expected = "http://127.0.0.1:#{NookDesktop.DashboardEndpoint.config(:url)[:port]}"
    conn.host == "127.0.0.1" and conn.port == NookDesktop.DashboardEndpoint.config(:url)[:port] and get_req_header(conn, "origin") == [expected]
  end

  defp dispatch(%{method: "GET"} = conn) do
    case H.Session.get(conn.req_cookies[@cookie]) do
      {:ok, session, previews} -> page(fetch_query_params(conn), session, previews)
      _ -> respond(conn, 401, pairing())
    end
  end
  defp dispatch(%{method: "POST"} = conn) do
    with true <- same_origin?(conn),
         [type] <- get_req_header(conn, "content-type"),
         true <- type == "application/x-www-form-urlencoded" or String.starts_with?(type, "application/x-www-form-urlencoded;"),
         {:ok, body, conn} <- read_body(conn, length: @max_body, read_length: @max_body, read_timeout: 2_000),
         true <- byte_size(body) <= @max_body do
      post(conn, URI.decode_query(body))
    else
      _ -> respond(conn, 403, "<p>Request rejected.</p>")
    end
  end
  defp dispatch(conn), do: respond(conn, 405, "<p>Method not allowed.</p>")

  defp post(conn, %{"action" => "pair", "code" => code} = params) when map_size(params) == 2 do
    case H.Session.pair(String.downcase(String.trim(code))) do
      {:ok, session} ->
        conn |> put_resp_cookie(@cookie, session.token, http_only: true, same_site: "Strict", max_age: 1800, path: "/jarvis", secure: false)
        |> redirect_to(nil)
      _ -> respond(conn, 403, pairing() <> "<p>Pairing rejected. Request a fresh code from the tray.</p>")
    end
  end
  defp post(conn, params) do
    token = conn.req_cookies[@cookie]
    with {:ok, session, _} <- H.Session.get(token),
         csrf when is_binary(csrf) <- params["csrf"],
         true <- byte_size(csrf) == byte_size(session.csrf) and Plug.Crypto.secure_compare(csrf, session.csrf) do
      if params["action"] == "logout" do
        H.Session.revoke(token)
        conn |> delete_resp_cookie(@cookie, path: "/jarvis") |> redirect_to(nil)
      else
        project = params["project"]
        outcome = if params["action"] in ["scan", "brief", "pin", "checkpoint", "reminder", "draft", "edit", "simulate", "run", "forget"] and project not in H.Registry.ids(),
          do: {:error, :unknown_project}, else: action(params["action"], project, params, token)
        case outcome do
          {:ok, selected, notice} -> page(conn, session, previews(token), selected, notice)
          :ok -> page(conn, session, previews(token), project, "Operation accepted. Review the correlated receipt or preview below.")
          {:error, reason} -> page(conn, session, previews(token), project, "Rejected: #{reason_label(reason)}")
          _ -> page(conn, session, previews(token), project, "Operation unavailable. Review receipts before retrying.")
        end
      end
    else
      _ -> respond(conn, 403, "<p>Session or CSRF check failed. Reopen the console from the tray.</p>")
    end
  end

  defp previews(token) do
    case H.Session.get(token) do
      {:ok, _, previews} -> previews
      _ -> %{}
    end
  end
  defp reason_label(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_label(_), do: "operation unavailable"

  defp action("enroll", _, %{"path" => path}, _) do
    with {:ok, id, disposition} <- H.Registry.enroll(path) do
      case Jarvis.enroll_project(@server, id) do
        :ok -> {:ok, id, "Checkout enrolled. Pin it explicitly and request a scan."}
        error ->
          if disposition == :new, do: H.Registry.remove(id)
          error
      end
    end
  end
  defp action("pin", id, _, _), do: H.Activity.pin(id)
  defp action("clear_pin", _, _, _), do: H.Activity.pin(nil)
  defp action("pause", _, _, _), do: H.Activity.pause()
  defp action("resume", _, _, _), do: H.Activity.resume()
  defp action("forget", id, %{"forget_id" => id}, _) do
    # Disable the durable host mapping first, then forget portable data. A
    # pending deletion is reconciled before the private runtime starts again.
    with true <- id in H.Registry.ids(), :ok <- H.Activity.pause(), :ok <- H.Activity.pin(nil),
         :ok <- H.Registry.mark_forget(id), :ok <- Jarvis.forget_project(@server, id), :ok <- H.Registry.remove(id) do
      {:ok, nil, "Project forgotten. Host remains paused."}
    else
      _ -> {:error, :forget_incomplete}
    end
  end
  defp action("scan", id, _, _) do
    operation = H.id()
    with true <- id in H.Registry.ids(), {:ok, _} <- Jarvis.scan(@server, operation, id), do: {:ok, id, "Scan submitted: #{operation}"}
  end
  defp action("brief", id, _, _) do
    operation = H.id()
    request = struct!(Jarvis.Cognition.Request, id: operation, project_id: id, kind: :brief_project, route: "ollama-local")
    with true <- id in H.Registry.ids(), {:ok, _} <- Jarvis.submit_cognition(@server, request), do: {:ok, id, "Local briefing submitted: #{operation}"}
  end
  defp action("checkpoint", id, %{"note" => text}, token),
    do: prepare(token, "checkpoint.save", %{"project_id" => id, "text" => text})
  defp action("reminder", id, params, token) do
    with {:ok, args} <- reminder(id, params), do: prepare(token, "reminder.create", args)
  end
  defp action(action, id, params, token) when action in ["draft", "edit", "simulate"] do
    with {:ok, args} <- reminder(id, params),
         %{"note" => text} <- params do
      recipe = %{"title" => "Wrap up", "steps" => [
        %{"capability" => "project.scan", "version" => 1, "args" => %{"project_id" => id}},
        %{"capability" => "checkpoint.save", "version" => 1, "args" => %{"project_id" => id, "text" => text}},
        %{"capability" => "reminder.create", "version" => 1, "args" => args},
        %{"capability" => "project.verify", "version" => 0, "args" => %{"project_id" => id}}
      ]}
      case action do
        "simulate" ->
          with {:ok, result} <- Jarvis.simulate_workflow(@server, id, recipe),
            do: {:ok, id, "SIMULATION ONLY (no effects): " <> inspect(result, limit: 100)}
        "draft" -> prepare(token, "workflow.draft", %{"project_id" => id, "recipe" => recipe})
        "edit" ->
          with {revision, ""} <- Integer.parse(params["revision"] || ""),
               {:ok, preview} <- Jarvis.prepare_edit(@server, H.id(), params["workflow"], revision, recipe),
               do: H.Session.remember(token, preview)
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
  defp action(action, id, %{"operation" => op, "digest" => digest}, token) when action in ["confirm", "deny"] do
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
  def reminder(id, %{"due" => due, "label" => label}) when is_binary(due) and byte_size(due) <= 40 do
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
      {:ok, _, _} -> render_page(conn, session, previews, project, notice)
      _ -> respond(conn, 401, pairing())
    end
  end
  defp render_page(conn, session, previews, project, notice) do
    projects = H.Registry.projects()
    selected = project || (if(is_struct(conn.query_params, Plug.Conn.Unfetched), do: nil, else: conn.query_params["project"])) || (Map.keys(projects) |> Enum.sort() |> List.first())
    selected = if Map.has_key?(projects, selected), do: selected, else: nil
    status = H.Activity.status()
    navigation = Enum.map(projects, fn {id, path} ->
      "<li><a href=\"/jarvis?project=#{e(id)}\">#{e(Path.basename(path))} (#{e(id)})</a></li>"
    end)
    health = Jarvis.snapshot(@server) |> Map.take([:mode, :durable?, :storage_ok?, :routes])
    project_body = if selected, do: project_view(session, selected), else: "<p>No selected project.</p>"
    approval = Enum.map(previews, fn {id, preview} ->
      due = preview.body |> due_times() |> Enum.map(fn ms -> DateTime.from_unix!(ms, :millisecond) |> DateTime.to_iso8601() end)
      hidden = hidden("operation", id) <> hidden("digest", preview.digest)
      "<section><h3>Exact approval (expires in at most 60 seconds)</h3>" <> pre(preview.body) <>
        "<p>UTC instant(s): #{e(Enum.join(due, ", "))}</p>" <>
        form(session, selected, "confirm", hidden, "Confirm exact action") <>
        form(session, selected, "deny", hidden, "Deny") <> "</section>"
    end)
    body = ["<h2>Private profile</h2><p>Keep legacy raw diagnostic capture paused while entering private content. Pair/Open from the native tray pauses it deliberately; resume capture only after ending the private session.</p><p>", e(notice), "</p>", pre(health), pre(status),
      "<p><a href=\"/jarvis#{if selected, do: "?project=" <> e(selected), else: ""}\">Refresh receipts</a></p>",
      form(session, selected, "pause", "", "Pause host"), form(session, selected, "resume", "", "Resume host"),
      form(session, selected, "logout", "", "End browser session"), "<h2>Projects</h2><ul>", navigation, "</ul>",
      form(session, nil, "enroll", input("path", "Absolute local checkout root", 2048), "Enroll checkout"),
      project_body, "<h2>Pending approvals</h2>", approval]
    respond(conn, 200, body)
  end

  defp due_times(value) when is_map(value), do: Enum.flat_map(value, fn {k, v} -> if k == "due_at_ms" and is_integer(v), do: [v], else: due_times(v) end)
  defp due_times(value) when is_list(value), do: Enum.flat_map(value, &due_times/1)
  defp due_times(_), do: []

  defp project_view(session, id) do
    recall = case Jarvis.recall(@server, id) do
      {:ok, value} -> value
      _ -> %{}
    end
    jobs = case Jarvis.list(@server, "jobs", id) do
      {:ok, records} -> records |> Enum.sort_by(& &1["created_at_ms"], :desc) |> Enum.take(12)
      _ -> []
    end
    job_views = Enum.map(jobs, fn j ->
      case Jarvis.job(@server, j["id"]) do
        {:ok, detail} -> ["<h4>", e(j["id"]), "</h4>", pre(Map.drop(detail, [:result])), "<p>Model commentary (not facts or authority):</p>", pre(detail.result)]
        _ -> []
      end
    end)
    reminders = case Jarvis.list(@server, "reminders", id) do {:ok, rs} -> rs; _ -> [] end
    workflows = case Jarvis.list(@server, "workflows", id) do {:ok, ws} -> ws; _ -> [] end
    note = "<label>Checkpoint note <textarea name=\"note\" maxlength=\"2048\" required></textarea></label>"
    reminder_fields = input("label", "Reminder label", 256) <> input("due", "Local ISO time with explicit offset (e.g. 2030-01-01T09:00:00-10:00)", 40)
    workflow_fields = input("workflow", "Existing workflow ID", 64) <> input("revision", "Current revision", 2)
    ["<h2>Selected project</h2><p>", e(id), "</p>",
      form(session, id, "pin", "", "Pin project"), form(session, id, "clear_pin", "", "Clear pin"),
      form(session, id, "scan", "", "Scan actual checkout"),
      "<h3>Authoritative facts / focus / checkpoint</h3><p>Absent scan facts are not zero. Stale facts are marked by the runtime.</p>", pre(recall),
      form(session, id, "checkpoint", note, "Preview checkpoint"), form(session, id, "brief", "", "Request local briefing"),
      "<h3>Reminder inbox (durable)</h3>", pre(reminders),
      "<p>Enter an explicit UTC offset for the selected civil time. Ambiguous DST times need a chosen offset; named-zone validation is not provided.</p>",
      form(session, id, "reminder", reminder_fields, "Preview reminder"),
      "<h3>Wrap-up recipes</h3><p>Verification step is simulation-only, including in a manual run.</p>", pre(workflows),
      form(session, id, "simulate", note <> reminder_fields, "Simulate without effects"),
      form(session, id, "draft", note <> reminder_fields, "Preview draft save"),
      form(session, id, "edit", workflow_fields <> note <> reminder_fields, "Preview revision edit"),
      form(session, id, "run", workflow_fields, "Preview manual run"),
      "<h3>Recent correlated jobs</h3>", job_views,
      "<h3>Forget project</h3><p>Pauses the host and deletes private project records and mapping. Type the exact project ID to confirm.</p>",
      form(session, id, "forget", input("forget_id", "Project ID", 64), "Forget project")]
  end

  defp pairing, do: "<p>Use the native Menu Nook tray's Pair Jarvis console action. Enter its one-use code here.</p><form method=\"post\" action=\"/jarvis\"><input type=\"hidden\" name=\"action\" value=\"pair\"><label>Pairing code <input name=\"code\" required maxlength=\"16\" autocomplete=\"off\"></label><button>Pair</button></form>"
  defp form(session, project, action, fields, label) do
    "<form method=\"post\" action=\"/jarvis\">" <> hidden("csrf", session.csrf) <> hidden("action", action) <>
      hidden("project", project || "") <> fields <> "<button>#{e(label)}</button></form>"
  end
  defp hidden(name, value), do: "<input type=\"hidden\" name=\"#{e(name)}\" value=\"#{e(value)}\">"
  defp input(name, label, max), do: "<label>#{e(label)} <input name=\"#{e(name)}\" maxlength=\"#{max}\" required></label>"
  defp pre(value), do: "<pre>" <> e(inspect(value, limit: 200, printable_limit: 16_384, pretty: true)) <> "</pre>"
  defp e(value), do: Phoenix.HTML.html_escape(to_string(value)) |> Phoenix.HTML.safe_to_string()
  defp redirect_to(conn, _), do: conn |> put_resp_header("location", "/jarvis") |> send_resp(303, "") |> halt()
  defp respond(conn, status, body) do
    conn |> security_headers() |> put_resp_content_type("text/html") |> send_resp(status, ["<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>Jarvis private console</title><link rel=\"stylesheet\" href=\"/assets/jarvis.css\"><main><h1>Jarvis private console</h1>", body, "</main></html>"]) |> halt()
  end
end
