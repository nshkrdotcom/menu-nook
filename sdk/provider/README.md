# Nook provider SDK

Implement the Nook.Provider behaviour in an ordinary Elixir application.

- snapshot/0 returns a status string and a list of actions. Every action
  has atom keys :id and :label. Optionally use context: "desktop" for an
  explicitly enrolled, user-triggered desktop snapshot.
- invoke/2 receives an action ID and either nil or a context map. Return :ok
  after a successful operation or {:error, reason} when the action is declined.
  Keep HTTP callbacks short. For durable work, hand off to your domain processes.
- Add the Nook.Provider child to enable the reference server. Pass handler,
  instance, port, and token options. Use an independent instance and port for
  each running release. If the listener cannot bind, the optional adapter logs
  the failure and leaves business processes running.

See examples/desktop for actions and examples/status for a read-only provider.
Both examples use ordinary Mix releases with distribution disabled. No provider
is required to install or run Menu Nook.
