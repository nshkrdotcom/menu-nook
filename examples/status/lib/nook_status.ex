defmodule NookStatus do
  use Application
  @behaviour Nook.Provider

  @impl Application
  def start(_type, _args) do
    options = [
      handler: __MODULE__,
      instance: System.get_env("NOOK_EXAMPLE_INSTANCE", "status-example"),
      port: String.to_integer(System.get_env("NOOK_EXAMPLE_PORT", "43128")),
      token: System.get_env("NOOK_EXAMPLE_TOKEN")
    ]

    Supervisor.start_link([{Nook.Provider, options}], strategy: :one_for_one)
  end

  @impl Nook.Provider
  def snapshot do
    {milliseconds, _} = :erlang.statistics(:wall_clock)
    %{status: "Status release uptime: #{div(milliseconds, 1000)}s", actions: []}
  end

  @impl Nook.Provider
  def invoke(_, _), do: {:error, :unknown_action}
end
