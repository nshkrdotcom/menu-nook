# Offline, explicit operator authorization. Never invoked by ordinary startup.
alias NookDesktop.JarvisHost, as: H
for app <- [:jarvis, :exqlite, :ollixir], do: {:ok, _} = Application.ensure_all_started(app)
{:ok, config} = H.configuration()

if Map.get(config, :journal_format) == 1,
  do:
    raise(
      "Historical checkout fixture is not a current-format qualification or administration entry point"
    )

{:ok, registry} = H.Registry.start_link(Map.put(config, :checkout_owner, self()))

try do
  scopes = JSON.decode!(System.fetch_env!("NOOK_JARVIS_PRODUCT_SCOPES"))
  mode = System.fetch_env!("NOOK_JARVIS_PRODUCT_AUTHORITY")
  true = is_list(scopes) and Enum.all?(scopes, &is_binary/1)
  true = mode in ["grant", "revoke"]

  for path <- scopes do
    {:ok, project, _} = H.Registry.enroll(path)
    :ok = H.Registry.checkout_grant(project, mode == "grant")
    IO.puts("Checkout #{mode}: #{Path.basename(path)}")
  end

  IO.puts("Persistent global pause preserved: #{H.Registry.checkout_policy().paused}")
after
  GenServer.stop(registry)
end
