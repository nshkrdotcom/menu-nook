# Tests are compiled only with the explicit Jarvis dependency. Native Windows
# transport requires a matching compiled helper; this test never fakes display.
if Code.ensure_loaded?(Jarvis) and Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule NookDesktop.JarvisHostIntegrationTest do
    use ExUnit.Case, async: false
    alias NookDesktop.JarvisHost, as: H
    @server NookDesktop.Jarvis

    defp settle(id, remaining \\ 200)
    defp settle(_, 0), do: flunk("job did not settle")
    defp settle(id, n) do
      case Jarvis.job(@server, id) do
        {:ok, %{job: %{"status" => status}} = result} when status not in ["pending", "running"] -> result
        _ -> Process.sleep(50); settle(id, n - 1)
      end
    end

    test "private HTTP console rejects unpaired, cross-origin, replay and bad CSRF" do
      dir = Path.join(System.tmp_dir!(), "nook-http-" <> H.id())
      File.mkdir!(dir)
      unless match?({:win32, _}, :os.type()), do: File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      config = %{dir: dir, path: Path.join(dir, "jarvis.sqlite3"), git: nil, model: nil, helper: nil}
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
      assert (get.() |> H.Console.call([])).status == 401
      code = String.duplicate("c", 16)
      assert :ok = H.Session.offer(code, 60_000)
      pair = %{"action" => "pair", "code" => code}
      assert (post.(pair, "https://example.invalid") |> H.Console.call([])).status == 403
      paired = post.(pair, origin) |> H.Console.call([])
      assert paired.status == 303
      cookie = paired.resp_cookies["_nook_jarvis"]
      assert cookie.http_only
      assert (post.(pair, origin) |> H.Console.call([])).status == 403
      private = get.() |> Plug.Test.put_req_cookie("_nook_jarvis", cookie.value) |> H.Console.call([])
      assert private.status == 200
      assert private.resp_body =~ "Private profile"
      denied = post.(%{"action" => "pause", "csrf" => "wrong"}, origin)
        |> Plug.Test.put_req_cookie("_nook_jarvis", cookie.value) |> H.Console.call([])
      assert denied.status == 403
      assert Jarvis.snapshot(@server).mode == :running
    end

    @tag :real_checkout
    test "real scan, paired approval, SQLite checkpoint and due reminder recover" do
      checkout = System.fetch_env!("NOOK_JARVIS_SMOKE_CHECKOUT")
      git = System.fetch_env!("NOOK_JARVIS_GIT")
      parent = System.fetch_env!("NOOK_JARVIS_SMOKE_PRIVATE_PARENT")
      dir = Path.join(parent, "nook-smoke-" <> H.id())
      File.mkdir!(dir)
      unless match?({:win32, _}, :os.type()), do: File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf!(dir) end)
      # Helper is used for real Windows scanning, but no native activity or
      # pairing is simulated as a product claim. Start components explicitly.
      config = %{dir: dir, path: Path.join(dir, "jarvis.sqlite3"), git: git,
        model: nil, helper: System.get_env("NOOK_JARVIS_NATIVE")}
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
      code = String.duplicate("a", 16)
      assert :ok = H.Session.offer(code, 60_000)
      assert {:ok, session} = H.Session.pair(code)
      op = H.id()
      assert {:ok, p} = Jarvis.prepare(@server, op, "checkpoint.save", 1, %{"project_id" => project, "text" => "smoke checkpoint"})
      assert :ok = H.Session.remember(session.token, p)
      assert {:error, :preview_denied} = H.Session.decide("other", op, p.digest, true)
      assert {:error, :preview_denied} = H.Session.decide(session.token, op, "wrong", true)
      assert {:ok, _} = H.Session.decide(session.token, op, p.digest, true)
      assert %{job: %{"status" => "verified"}} = settle(op)
      reminder = H.id()
      due = System.system_time(:millisecond) + 2_000
      assert {:ok, p} = Jarvis.prepare(@server, reminder, "reminder.create", 1, %{"project_id" => project, "label" => "private smoke reminder", "due_at_ms" => due, "timezone" => "UTC"})
      assert :ok = H.Session.remember(session.token, p)
      assert {:ok, _} = H.Session.decide(session.token, reminder, p.digest, true)
      assert %{job: %{"status" => "verified"}} = settle(reminder)
      stop_supervised!(:runtime)
      stop_supervised!(H.Registry)
      Process.sleep(max(10, due - System.system_time(:millisecond) + 50))
      start_supervised!({H.Registry, config})
      assert H.Registry.ids() == [project]
      start_supervised!(%{id: :runtime, start: {H.Supervisor, :start_runtime, [config]}})
      assert {:ok, %{"checkpoint" => %{"text" => "smoke checkpoint"}, "facts" => %{"scan_stale" => true}}} = Jarvis.recall(@server, project)
      assert :ok = Jarvis.tick(@server)
      assert {:ok, [%{"id" => ^reminder, "label" => "Jarvis reminder", "delivery" => "pending"}]} = Jarvis.outbox(@server)
      # Host receipt exercised; actual native display deliberately not claimed.
      assert :ok = Jarvis.acknowledge_notification(@server, reminder, "delivered_to_host")
      assert :ok = Jarvis.acknowledge_notification(@server, reminder, "delivered_to_host")
      assert {:ok, [%{"id" => ^reminder, "delivery" => "delivered_to_host"}]} = Jarvis.outbox(@server)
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
