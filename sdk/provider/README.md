<p align="center">
  <img src="assets/nook_provider.svg" alt="Nook Provider" width="200" height="200" />
</p>

# Nook Provider (`nook_provider`)

Use this Elixir library to show application status and actions in the Windows tray. Your application runs under its own supervisor and can keep running when Menu Nook closes.

## Choose an interface

| Interface | What your application does |
| --- | --- |
| HTTP | `Nook.Provider` serves bearer-authenticated `GET /nook/v1/views` and `POST /nook/v1/actions` through Plug and Bandit on `127.0.0.1`. The router adds VM uptime, PID, process count and memory use. |
| WebSocket | `Nook.Provider.Socket` upgrades `GET /nook/v1/stream`. Call `Nook.Provider.notify/4` to send a notification or `Nook.Provider.push_view/1` to request a refresh. |
| Optional Windows capture | `Nook.CapturePipe` reads framed batches from `\\.\pipe\menu-nook-capture` through Erlang's `:file` module. This owner-only stream may contain sensitive input. |

## Register a provider

Implement the `Nook.Provider` behaviour in your application module:

```elixir
defmodule MyApp.Nook do
  @behaviour Nook.Provider

  @impl true
  def snapshot do
    %{
      status: "Ready",
      actions: [
        %{id: "app.ping", label: "Send ping"}
      ]
    }
  end

  @impl true
  def invoke("app.ping", _context), do: :ok
  def invoke(_, _), do: {:error, :unknown_action}
end
```

Add the provider to your supervision tree. Set `NOOK_TOKEN` before starting the application.

```elixir
children = [
  {Nook.Provider,
   handler: MyApp.Nook,
   instance: "my-app",
   port: 43129,
   token: System.fetch_env!("NOOK_TOKEN")}
]
```

Use the same instance, port and token in a free [tray configuration slot](../../README.md#provider-framework). Restart the tray and choose **Send ping**. The example acknowledges the action without changing state. If the adapter cannot bind its port, check the provider warning and select an unused port. `System.fetch_env!/1` raises during configuration if the token is missing.

## Receive capture batches

Only enable capture for a trusted handler. Implement `handle_capture/1` on the handler module and return `:ok`. Then add `{Nook.CapturePipe, handler: MyApp.Nook}` as a separate child. The callback receives decoded `capture_batch` maps. Keep raw input out of logs.

See the [provider protocol](../../protocol/provider-v1.md), [read-only example](../../examples/status) and [desktop example](../../examples/desktop).

## License

MIT - Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE).
