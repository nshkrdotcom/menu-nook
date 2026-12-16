<p align="center">
  <img src="assets/nook_status.svg" alt="Nook Status" width="200" height="200" />
</p>

# Nook Status (`nook_status`)

Run this example beside Desktop Lab to see how the tray handles two providers. Status reports VM uptime in seconds. It exposes no actions and runs in its own BEAM with a separate supervision tree.

The default instance is `status-example` on `127.0.0.1:43128`. To change either value, set `NOOK_EXAMPLE_INSTANCE` or `NOOK_EXAMPLE_PORT` and use the same values in `tray.ini`.

## Running

Choose a private token of 32 to 63 characters from `[A-Za-z0-9_.-]` and start the provider from `examples/status`:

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

Restart the tray to load the new entry. Open **Status Example (Elixir)** and check that the uptime increases when you choose **Refresh integrations**. If the entry is unavailable, check that the port, instance and token match the running provider.

## License

MIT - Copyright (c) 2026 nshkrdotcom. See [LICENSE](LICENSE).
