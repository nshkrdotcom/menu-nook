defmodule NookDesktop.BuildTargetTest do
  use ExUnit.Case, async: true

  test "only the paired application contains the private profile and console" do
    paired = Mix.target() == :host

    for module <- [
          Jarvis.ProfileGate,
          NookDesktop.JarvisHost.Console,
          NookDesktop.JarvisHost.ProfileOwner
        ] do
      assert Code.ensure_loaded?(module) == paired
    end
  end

  if Mix.target() == :host do
    test "paired dashboard root opens the private console without a native special case" do
      alias NookDesktop.JarvisHost.Console
      conn = Console.call(Plug.Test.conn(:get, "/"), [])
      assert conn.halted
      assert conn.status == 303
      assert Plug.Conn.get_resp_header(conn, "location") == ["/jarvis"]
      assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]
      refute Console.call(Plug.Test.conn(:post, "/"), []).halted
    end
  else
    test "generic provider serves an authenticated view and performs its counter action without Jarvis" do
      start_supervised!(%{
        id: NookDesktop,
        start: {Agent, :start_link, [fn -> %{count: 0, desktop: nil} end, [name: NookDesktop]]}
      })

      config = %{
        token: String.duplicate("t", 32),
        instance: "desktop-example",
        boot: "generic-test",
        handler: NookDesktop
      }

      request = fn method, path, body ->
        method
        |> Plug.Test.conn(path, body)
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> config.token)
        |> Nook.Provider.Router.call(config)
      end

      view = request.(:get, "/nook/v1/views", "")
      assert view.status == 200
      assert JSON.decode!(view.resp_body)["status"] =~ "Count: 0"

      action = JSON.encode!(%{
        boot: config.boot,
        action: "counter.increment",
        request_id: "increment",
        desktop: nil
      })

      assert request.(:post, "/nook/v1/actions", action).status == 200
      assert NookDesktop.snapshot().status =~ "Count: 1"
    end
  end
end
