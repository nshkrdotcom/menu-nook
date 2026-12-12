# Tests are compiled only with the explicit Jarvis dependency. Native Windows
# transport requires a matching compiled helper; this test never fakes display.
if Code.ensure_loaded?(Jarvis) and Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule NookDesktop.JarvisHostIntegrationTest do
    use ExUnit.Case, async: false
    alias NookDesktop.JarvisHost, as: H
    alias NookDesktop.ControlFixture
    @server NookDesktop.Jarvis

    defp settle(id, remaining \\ 200)
    defp settle(_, 0), do: flunk("job did not settle")

    defp settle(id, n) do
      case Jarvis.job(@server, id) do
        {:ok, %{job: %{"status" => status}} = result} when status not in ["pending", "running"] ->
          result

        _ ->
          Process.sleep(50)
          settle(id, n - 1)
      end
    end

    defp await_report(report, remaining \\ 100)
    defp await_report(_, 0), do: flunk("private work report never became ready")

    defp await_report(report, remaining) do
      case report.() |> H.Console.call([]) do
        %{status: 200} = response ->
          response

        %{status: 503} ->
          Process.sleep(50)
          await_report(report, remaining - 1)

        response ->
          flunk("unexpected report status: #{response.status}")
      end
    end

    test "local qualification report is unavailable until host startup and never creates a session" do
      start_supervised!({Phoenix.PubSub, name: NookDesktop.PubSub})
      start_supervised!(NookDesktop.DashboardEndpoint)
      origin = "http://127.0.0.1:#{NookDesktop.DashboardEndpoint.config(:url)[:port]}"
      report = fn -> Plug.Test.conn(:get, origin <> "/jarvis?report=1") end
      before_start = report.() |> H.Console.call([])
      assert before_start.status == 503
      assert Plug.Conn.get_resp_header(before_start, "retry-after") == ["2"]
      assert Plug.Conn.get_resp_header(before_start, "set-cookie") == []

      assert (report.()
              |> Plug.Conn.put_req_header("origin", "https://example.invalid")
              |> H.Console.call([])).status == 403

      assert (report.()
              |> Plug.Conn.put_req_header("sec-fetch-site", "cross-site")
              |> H.Console.call([])).status == 403

      assert (Map.put(report.(), :remote_ip, {192, 0, 2, 1}) |> H.Console.call([])).status == 403

      assert (Plug.Test.conn(:post, origin <> "/jarvis?report=1") |> H.Console.call([])).status ==
               403

      dir = Path.join(System.tmp_dir!(), "nook-readiness-" <> H.id())
      File.mkdir!(dir)
      unless match?({:win32, _}, :os.type()), do: File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      code = H.id()

      config = %{
        dir: dir,
        path: Path.join(dir, "jarvis.sqlite3"),
        git: nil,
        model: nil,
        helper: nil,
        exchange: ControlFixture.exchange(code, self())
      }

      start_supervised!({H.Supervisor, config})
      assert_receive :poll_seen, 2_000
      assert_receive :poll_seen, 2_000
      {:ok, session} = H.Session.pair(code)
      response = await_report(report)
      assert H.Checkout.status().configured
      assert response.status == 200
      assert response.resp_body =~ "Private profile. Local work understanding."
      refute response.resp_body =~ "<form"
      assert Plug.Conn.get_resp_header(response, "set-cookie") == []
      assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store, max-age=0"]
      assert {:ok, ^session, %{}} = H.Session.get(session.token)
    end

    test "private HTTP console requires a code and rejects cross-origin requests and bad CSRF" do
      dir = Path.join(System.tmp_dir!(), "nook-http-" <> H.id())
      File.mkdir!(dir)
      unless match?({:win32, _}, :os.type()), do: File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      code = H.id()

      config = %{
        dir: dir,
        path: Path.join(dir, "jarvis.sqlite3"),
        git: nil,
        model: nil,
        helper: nil,
        exchange: ControlFixture.exchange(code, self())
      }

      assert is_pid(start_supervised!({H.Supervisor, config}))
      start_supervised!({Phoenix.PubSub, name: NookDesktop.PubSub})
      start_supervised!(NookDesktop.DashboardEndpoint)
      origin = "http://127.0.0.1:#{NookDesktop.DashboardEndpoint.config(:url)[:port]}"
      get = fn -> Plug.Test.conn(:get, origin <> "/jarvis") end

      post = fn params, request_origin ->
        Plug.Test.conn(:post, origin <> "/jarvis", URI.encode_query(params))
        |> Plug.Conn.put_req_header("origin", request_origin)
        |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      end

      assert (get.()
              |> Plug.Conn.put_req_header("sec-fetch-site", "cross-site")
              |> H.Console.call([])).status == 403

      assert_receive :poll_seen, 2_000
      assert_receive :poll_seen, 2_000
      challenge = get.() |> H.Console.call([])
      assert challenge.resp_body =~ "Pair Jarvis console"
      refute Map.has_key?(challenge.resp_cookies, "_nook_jarvis")
      nonce = challenge.resp_cookies["_nook_pair"].value

      pair = fn value ->
        post.(%{"action" => "pair", "code" => value, "csrf" => nonce}, origin)
        |> Plug.Test.put_req_cookie("_nook_pair", nonce)
        |> H.Console.call([])
      end

      assert pair.(H.id()).status == 403
      private = pair.(code)
      assert pair.(code).status == 403
      assert private.status == 200
      assert private.resp_body =~ "Private profile"
      assert Plug.Conn.get_resp_header(private, "referrer-policy") == ["same-origin"]

      H.Trace.emit(:git_command, %{
        component: :scanner,
        operation: :history,
        stdout: "PRIVATE-MARKER"
      })

      trace = fn -> Plug.Test.conn(:get, origin <> "/jarvis?trace=1") end
      response = trace.() |> H.Console.call([])
      assert response.status == 200

      assert %{"available" => true, "schema" => 1, "events" => events} =
               JSON.decode!(response.resp_body)

      assert Enum.any?(events, &(&1["event"] == "git_command"))
      refute response.resp_body =~ "PRIVATE-MARKER"
      assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store, max-age=0"]

      assert (trace.()
              |> Plug.Conn.put_req_header("origin", "https://example.invalid")
              |> H.Console.call([])).status == 403

      assert (trace.()
              |> Plug.Conn.put_req_header("sec-fetch-site", "cross-site")
              |> H.Console.call([])).status == 403

      assert (Map.put(trace.(), :remote_ip, {192, 0, 2, 1}) |> H.Console.call([])).status == 403
      cookie = private.resp_cookies["_nook_jarvis"]
      assert cookie.http_only

      assert (post.(%{"action" => "pause"}, "https://example.invalid")
              |> Plug.Test.put_req_cookie("_nook_jarvis", cookie.value)
              |> H.Console.call([])).status == 403

      assert (post.(%{"action" => "pause"}, origin) |> H.Console.call([])).status == 403

      denied =
        post.(%{"action" => "pause", "csrf" => "wrong"}, origin)
        |> Plug.Test.put_req_cookie("_nook_jarvis", cookie.value)
        |> H.Console.call([])

      assert denied.status == 403
      assert Jarvis.snapshot(@server).mode == :running

      {:ok, session, _} = H.Session.get(cookie.value)
      params = %{"action" => "model", "model" => "", "csrf" => session.csrf}

      submit = fn fields, request_origin ->
        post.(fields, request_origin)
        |> Plug.Test.put_req_cookie("_nook_jarvis", cookie.value)
        |> H.Console.call([])
      end

      # The response policy allows same-origin browser forms to send Origin.
      # Never admit null or foreign origins, even with a valid session and CSRF.
      assert submit.(params, "null").status == 403
      assert submit.(params, "https://example.invalid").status == 403
      saved = submit.(params, origin)
      assert saved.status == 200
      assert saved.resp_body =~ "Operation accepted."
      assert H.Registry.preferences().model == nil

      auto = %{"action" => "auto_review", "enabled" => "1", "csrf" => session.csrf}
      refute H.Registry.preferences().auto_review
      assert submit.(auto, "null").status == 403
      refute H.Registry.preferences().auto_review
      accepted = submit.(auto, origin)
      assert accepted.status == 200
      assert accepted.resp_body =~ "Operation accepted."
      assert H.Registry.preferences().auto_review
    end

    @tag :real_checkout
    test "real scan, session approval, SQLite checkpoint and due reminder recover" do
      checkout = System.fetch_env!("NOOK_JARVIS_SMOKE_CHECKOUT")
      git = System.fetch_env!("NOOK_JARVIS_GIT")
      parent = System.fetch_env!("NOOK_JARVIS_SMOKE_PRIVATE_PARENT")
      dir = Path.join(parent, "nook-smoke-" <> H.id())
      File.mkdir!(dir)
      unless match?({:win32, _}, :os.type()), do: File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      # Use the actual Windows scan helper with explicitly started components.
      config = %{
        dir: dir,
        path: Path.join(dir, "jarvis.sqlite3"),
        git: git,
        model: nil,
        helper: System.get_env("NOOK_JARVIS_NATIVE")
      }

      start_supervised!({H.Registry, config})
      start_supervised!(%{id: :runtime, start: {H.Supervisor, :start_runtime, [config]}})
      start_supervised!(H.Session)
      assert {:ok, project, :new} = H.Registry.enroll(checkout)
      assert :ok = Jarvis.enroll_project(@server, project)
      scan = H.id()
      assert {:ok, _} = Jarvis.scan(@server, scan, project)
      assert %{job: %{"status" => "verified"}, receipt: receipt} = settle(scan, 400)
      assert receipt
      assert {:ok, %{"facts" => %{"scan" => %{"branch" => _}}}} = Jarvis.recall(@server, project)
      Process.register(self(), H.Activity)
      assert {:ok, session} = ControlFixture.pair()
      op = H.id()

      assert {:ok, p} =
               Jarvis.prepare(@server, op, "checkpoint.save", 1, %{
                 "project_id" => project,
                 "text" => "smoke checkpoint"
               })

      assert :ok = H.Session.remember(session.token, p)
      assert {:error, :preview_denied} = H.Session.decide("other", op, p.digest, true)
      assert {:error, :preview_denied} = H.Session.decide(session.token, op, "wrong", true)
      assert {:ok, _} = H.Session.decide(session.token, op, p.digest, true)
      assert %{job: %{"status" => "verified"}} = settle(op)
      reminder = H.id()
      due = System.system_time(:millisecond) + 2_000

      assert {:ok, p} =
               Jarvis.prepare(@server, reminder, "reminder.create", 1, %{
                 "project_id" => project,
                 "label" => "private smoke reminder",
                 "due_at_ms" => due,
                 "timezone" => "UTC"
               })

      assert :ok = H.Session.remember(session.token, p)
      assert {:ok, _} = H.Session.decide(session.token, reminder, p.digest, true)
      assert %{job: %{"status" => "verified"}} = settle(reminder)
      stop_supervised!(:runtime)
      stop_supervised!(H.Registry)
      Process.sleep(max(10, due - System.system_time(:millisecond) + 50))
      start_supervised!({H.Registry, config})
      assert H.Registry.ids() == [project]
      start_supervised!(%{id: :runtime, start: {H.Supervisor, :start_runtime, [config]}})

      assert {:ok,
              %{
                "checkpoint" => %{"text" => "smoke checkpoint"},
                "facts" => %{"scan_stale" => true}
              }} = Jarvis.recall(@server, project)

      assert :ok = Jarvis.tick(@server)

      assert {:ok, [%{"id" => ^reminder, "label" => "Jarvis reminder", "delivery" => "pending"}]} =
               Jarvis.outbox(@server)

      # Host receipt exercised; actual native display deliberately not claimed.
      assert :ok = Jarvis.acknowledge_notification(@server, reminder, "delivered_to_host")
      assert :ok = Jarvis.acknowledge_notification(@server, reminder, "delivered_to_host")

      assert {:ok, [%{"id" => ^reminder, "delivery" => "delivered_to_host"}]} =
               Jarvis.outbox(@server)

      assert :ok = Jarvis.pause(@server)
      assert :ok = H.Registry.mark_forget(project)
      assert H.Registry.ids() == []
      stop_supervised!(:runtime)
      stop_supervised!(H.Registry)
      start_supervised!({H.Registry, config})
      start_supervised!(%{id: :runtime, start: {H.Supervisor, :start_runtime, [config]}})
      assert H.Registry.startup_ids() == []
      assert {:error, _} = Jarvis.recall(@server, project)
    end
  end
end
