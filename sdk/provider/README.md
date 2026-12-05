<p align="center">
  <img src="assets/nook_provider.svg" alt="Nook Provider" width="200" height="200" />
</p>

# Nook Provider (`nook_provider`)

The reusable Elixir/OTP SDK for exposing independent BEAM applications to **Menu Nook** over local IPv4 loopback HTTP, WebSocket push, and the owner-only Windows Named Pipe capture stream.

`nook_provider` keeps your BEAM completely decoupled from the native Windows tray: closing or restarting Menu Nook never interrupts your OTP supervision tree, and your application runs normally even when Menu Nook is not installed.

## Features

- **Provider HTTP/JSON Adapter (`Nook.Provider`, `Nook.Provider.Router`)**: Runs a minimal, loopback-only Bandit/Plug server (`127.0.0.1`) serving `GET /nook/v1/views` and `POST /nook/v1/actions` with Bearer token authentication and automatic BEAM runtime health reporting (`app | PID | Uptime | Procs | MB`).
- **Live Push Notifications (`Nook.Provider.Socket`)**: Upgrades `GET /nook/v1/stream` to a WebSocket so any Elixir process can call `Nook.Provider.notify/4` or `Nook.Provider.push_view/1`.
- **Windows Named Pipe Capture Consumer (`Nook.CapturePipe`)**: Connects to Menu Nook's owner-only local Named Pipe (`\\.\pipe\menu-nook-capture`) using Erlang's built-in `:file` module (zero NIFs) and delivers framed `capture_batch` events to `handle_capture/1`.
- **Failure Containment**: Port-bind failures or missing credentials log a warning and disable the integration without crashing your domain supervision tree.

## Usage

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

Add `Nook.Provider` (and optionally `Nook.CapturePipe`) to your supervision tree:

```elixir
children = [
  {Nook.Provider,
   handler: MyApp.Nook,
   instance: "my-app",
   port: 43129,
   token: System.fetch_env!("NOOK_TOKEN")},
  {Nook.CapturePipe, handler: MyApp.Nook}
]
```

## License

MIT License — Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE) for details.
