import Config

port =
  case Integer.parse(System.get_env("NOOK_LIVEVIEW_PORT", "47291")) do
    {port, ""} when port in 1..65_535 -> port
    _ -> raise "NOOK_LIVEVIEW_PORT must be an integer from 1 to 65535"
  end

config :nook_desktop, NookDesktop.DashboardEndpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "127.0.0.1", port: port],
  http: [ip: {127, 0, 0, 1}, port: port],
  check_origin: ["http://127.0.0.1:#{port}"],
  pubsub_server: NookDesktop.PubSub,
  secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64)),
  live_view: [signing_salt: "desktop-live"],
  server: config_env() != :test
