<p align="center">
  <img src="assets/nook_status.svg" alt="Nook Status" width="200" height="200" />
</p>

# Nook Status (`nook_status`)

A minimal, read-only Elixir/OTP example provider for **Menu Nook** demonstrating multi-BEAM operation.

`nook_status` runs as a completely independent BEAM process alongside `nook_desktop` (or any other provider) on its own IPv4 loopback port (`127.0.0.1:43128`) and reports live VM uptime to the Menu Nook tray without sharing state, ports, or supervision trees with other providers.

## Running

Set a 32–63 character Bearer token and start the provider from `examples/status`:

```powershell
$env:NOOK_EXAMPLE_TOKEN = "<your-32+-char-random-token>"
mix deps.get
mix run --no-halt
```

Enroll it in a free `[providerN]` section of `%LOCALAPPDATA%\Programs\Menu Nook\tray.ini`:

```ini
[provider2]
name=Status Example (Elixir)
instance=status-example
port=43128
token=<your-32+-char-random-token>
```

Restart Menu Nook (or click **Refresh integrations**) to see `● Status Example (Elixir) (:43128)` appear alongside your other providers.

## License

MIT License — Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE) for details.
