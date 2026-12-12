defmodule NookDesktop.JarvisAvailabilityTest do
  use ExUnit.Case, async: false
  alias NookDesktop.JarvisHost.Availability

  test "absence does not run a retry loop" do
    parent = self()

    start_supervised!(
      {Availability,
       start: fn ->
         send(parent, :probe)
         :setup_required
       end}
    )

    assert_receive :probe
    assert Availability.status() == :setup_required
    refute_receive :probe, 1_100
  end

  test "losing the private supervisor leaves availability alive and retries once" do
    parent = self()

    owner =
      start_supervised!(
        {Availability,
         start: fn ->
           {:ok, child} = Supervisor.start_link([], strategy: :one_for_one)
           send(parent, {:started, child})
           {:ok, child}
         end}
      )

    assert_receive {:started, child}
    Supervisor.stop(child)
    assert_receive {:started, replacement}, 2_500
    assert replacement != child and Process.alive?(owner)
    assert Availability.status() == :running
    refute_receive {:started, _}
  end
end
