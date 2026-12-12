defmodule NookDesktop do
  @moduledoc "Desktop Lab provider and dashboard application."
  use Application
  @behaviour Nook.Provider
  require Logger
  alias NookDesktop.CaptureStore

  @impl Application
  def start(_type, _args) do
    token = System.get_env("NOOK_EXAMPLE_TOKEN")
    port = String.to_integer(System.get_env("NOOK_EXAMPLE_PORT", "43127"))
    instance = System.get_env("NOOK_EXAMPLE_INSTANCE", "desktop-example")

    Supervisor.start_link(
      [
        %{
          id: __MODULE__,
          start:
            {Agent, :start_link,
             [
               fn -> %{count: 0, desktop: nil, capture_count: 0, last_ev: nil} end,
               [name: __MODULE__]
             ]}
        },
        {Phoenix.PubSub, name: NookDesktop.PubSub},
        CaptureStore,
        {Nook.Provider, handler: __MODULE__, token: token, port: port, instance: instance},
        {Nook.CapturePipe, handler: __MODULE__, name: NookDesktop.CapturePipe},
        Supervisor.child_spec(NookDesktop.DashboardEndpoint,
          start: {__MODULE__, :start_dashboard, []}
        )
      ] ++ jarvis_children(),
      strategy: :one_for_one
    )
  end

  def start_dashboard do
    case NookDesktop.DashboardEndpoint.start_link() do
      {:error, _reason} ->
        Logger.warning("Desktop LiveView dashboard could not start")
        :ignore

      result ->
        result
    end
  end

  @impl Nook.Provider
  def snapshot do
    dashboard_port = dashboard_port()

    snapshot =
      Agent.get(__MODULE__, fn %{
                                 count: count,
                                 desktop: desktop,
                                 capture_count: cap,
                                 last_ev: last
                               } ->
        cap_part = if cap > 0, do: " | Cap: #{cap} (#{last})", else: ""

        status =
          case desktop do
            nil ->
              "Count: #{count}#{cap_part}"

            %{
              "x" => x,
              "y" => y,
              "window_width" => w,
              "window_height" => h,
              "monitor_width" => mw,
              "monitor_height" => mh
            } ->
              "Count: #{count}#{cap_part} | Ptr #{x},#{y} | Win #{w}x#{h} | Mon #{mw}x#{mh}"
          end

        %{
          status: "#{dashboard_status(dashboard_port)} | #{status}",
          dashboard_port: dashboard_port,
          actions: [
            %{id: "counter.increment", label: "Increment Elixir counter"},
            %{id: "desktop.snapshot", label: "Send desktop snapshot", context: "desktop"},
            %{id: "demo.notify", label: "Test BEAM push notification"}
          ]
        }
      end)

    with_private_status(snapshot)
  end

  if Mix.target() == :host do
    defp jarvis_children, do: [NookDesktop.JarvisHost.Availability]

    defp with_private_status(snapshot) do
      case NookDesktop.JarvisHost.Availability.status() do
        :setup_required ->
          %{snapshot | status: snapshot.status <> " | Private setup required"}

        :recovery_required ->
          %{snapshot | status: snapshot.status <> " | Private recovery required"}

        _ ->
          snapshot
      end
    end
  else
    defp jarvis_children, do: []
    defp with_private_status(snapshot), do: snapshot
  end

  defp dashboard_port do
    if Process.whereis(NookDesktop.DashboardEndpoint) do
      NookDesktop.DashboardEndpoint.config(:url)[:port]
    end
  end

  defp dashboard_status(nil), do: "LiveView unavailable"
  defp dashboard_status(port), do: "LiveView: http://127.0.0.1:#{port}/"

  @impl Nook.Provider
  def handle_capture(%{"events" => events} = batch) when is_list(events) do
    case List.last(events) do
      %{"t" => last_type} ->
        Agent.update(__MODULE__, fn s ->
          %{s | capture_count: s.capture_count + length(events), last_ev: last_type}
        end)

      _ ->
        :ok
    end

    CaptureStore.ingest(batch)
    :ok
  end

  def handle_capture(_), do: :ok

  @impl Nook.Provider
  def invoke("counter.increment", nil) do
    Agent.update(__MODULE__, &Map.update!(&1, :count, fn count -> count + 1 end))
  end

  def invoke("desktop.snapshot", desktop) do
    Agent.update(__MODULE__, &Map.put(&1, :desktop, desktop))
    Logger.info("Desktop snapshot received: #{inspect(desktop)}")
    :ok
  end

  def invoke("demo.notify", nil) do
    instance = System.get_env("NOOK_EXAMPLE_INSTANCE", "desktop-example")
    Nook.Provider.notify(instance, "Desktop Lab (BEAM)", "Live WebSocket push from Elixir!")
    :ok
  end

  def invoke(_, _), do: {:error, :unknown_action}
end
