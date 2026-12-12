defmodule NookDesktop.JarvisAvailabilityTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.Availability

  defp availability(start) do
    parent = self()

    schedule = fn owner, message, delay ->
      send(parent, {:scheduled, owner, message, delay})
      make_ref()
    end

    start_supervised!({Availability, name: nil, start: start, schedule: schedule})
  end

  test "absence schedules no retry" do
    owner = availability(fn -> :setup_required end)
    assert Availability.status(owner) == :setup_required
    refute_received {:scheduled, _, _, _}
  end

  test "only the current retry can replace a lost supervisor" do
    owner = availability(fn -> Supervisor.start_link([], strategy: :one_for_one) end)
    assert_receive {:scheduled, ^owner, {:healthy, child}, 60_000}
    Supervisor.stop(child)
    assert_receive {:scheduled, ^owner, restart, 1_000}
    send(owner, {:restart, make_ref()})
    assert Availability.status(owner) == :recovery_required
    send(owner, restart)
    assert_receive {:scheduled, ^owner, {:healthy, replacement}, 60_000}
    assert replacement != child
    Supervisor.stop(replacement)
    assert_receive {:scheduled, ^owner, next, 2_000}
    send(owner, restart)
    assert Availability.status(owner) == :recovery_required
    send(owner, next)
    assert Availability.status(owner) == :running
  end
end
