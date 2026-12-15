if Mix.target() == :host do
  defmodule NookDesktop.ActivityLabTest do
    use ExUnit.Case, async: true
    alias NookDesktop.JarvisHost.ActivityLab.{ReplayReader, Scenario, Session}

    test "render acknowledgement is bound to a visible outstanding frame and publication" do
      sent = %{visible: true, frame: "frame", sent: 42, sent_publication: %{id: "result"}}
      assert Session.valid_ack?(sent, "frame", 42, "result")
      refute Session.valid_ack?(sent, "frame", 42, nil)
      refute Session.valid_ack?(sent, "other", 42, "result")
      refute Session.valid_ack?(sent, "frame", 43, "result")
      refute Session.valid_ack?(%{sent | visible: false}, "frame", 42, "result")
      refute Session.valid_ack?(%{sent | frame: nil}, "frame", 42, "result")
      assert Session.valid_ack?(%{sent | sent_publication: nil}, "frame", 42, nil)
    end

    test "normal native helper port exit preserves the replay cursor" do
      {name, args} =
        case :os.type() do
          {:win32, _} -> {"cmd.exe", [~c"/d", ~c"/c", ~c"exit 0"]}
          _ -> {"true", []}
        end

      executable = System.find_executable(name)
      assert is_binary(executable)

      port =
        Port.open({:spawn_executable, String.to_charlist(executable)}, [:exit_status, args: args])

      assert_receive {^port, {:exit_status, 0}}, 5_000
      state = %{cursor: 42, pending: %{rows: []}}
      assert {:noreply, ^state} = ReplayReader.handle_info({:EXIT, port, :normal}, state)
    end

    test "unexpected reader messages do not crash or log private values" do
      state = %{private: "fixture-private-reader-state"}
      message = {:unexpected, "fixture-private-reader-message"}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:noreply, ^state} = ReplayReader.handle_info(message, state)
        end)

      assert log =~ "Activity Lab replay reader received an unexpected message"
      refute log =~ "fixture-private-reader-state"
      refute log =~ "fixture-private-reader-message"
    end

    test "live recovery starts from the selected baseline, not the retention floor" do
      state = %{last_seq: nil, cursor: 200, lower: 12, recording: nil}
      page = %{id: 201, first_seq: 700, recording: "r"}

      refute ReplayReader.missing_page?(state, page)
      assert ReplayReader.missing_page?(state, %{page | id: 202})

      active = %{state | last_seq: 700, cursor: 201, recording: "r"}
      refute ReplayReader.missing_page?(active, %{page | id: 205, first_seq: 701})
      assert ReplayReader.missing_page?(active, %{page | id: 205, first_seq: 702})
      refute ReplayReader.missing_page?(active, %{page | id: 206, recording: "new", first_seq: 1})
    end

    test "format one preserves combined raw mouse fields, signed values and exact sequence" do
      mouse =
        <<42::little-64, 100::little-64, 200::little-64, 3::little-64, 4::little-64, 5::little-64,
          1::little-16, 0x0401::little-16, -120::little-signed-16, 1::little-16,
          -123::little-signed-32, 456::little-signed-32, -900::little-signed-32,
          2000::little-signed-32, 7::little-32, 8::little-32, 9::little-32, 0::little-32>>

      assert byte_size(mouse) == 88

      assert {:ok,
              [
                %{
                  seq: 42,
                  kind: :mouse,
                  origin: :measured,
                  flags: 1,
                  buttons: 0x0401,
                  wheel: -120,
                  valid: 1,
                  dx: -123,
                  dy: 456,
                  x: -900,
                  y: 2000,
                  subject: 4,
                  pointer: 5
                }
              ]} = ReplayReader.decode_mouse(mouse, "r", 1)

      assert {:error, :decode_failed} = ReplayReader.decode_mouse(mouse <> <<0>>, "r", 1)

      assert {:error, :decode_failed} =
               ReplayReader.decode_mouse(binary_part(mouse, 0, 84) <> <<1::little-32>>, "r", 1)
    end

    test "fictional recipes reproduce timing, distinct subjects, operation consequences and truth separately" do
      {rows, finish, truth} = Scenario.recipe(123, 4)
      assert {rows, finish, truth} == Scenario.recipe(123, 4)
      assert Scenario.expectation(4) == truth
      refute Scenario.expectation(5) == truth
      assert {rows, finish, truth} != Scenario.recipe(124, 4)
      assert Enum.map(rows, & &1.due_us) == Enum.sort(Enum.map(rows, & &1.due_us))
      assert rows |> Enum.map(& &1.subject) |> Enum.uniq() |> length() == 2
      assert Enum.any?(rows, &(&1.kind == :interruption))
      assert Enum.any?(rows, &(&1.kind == :resume))
      assert Enum.any?(rows, &(&1.kind == :composition))
      assert Enum.all?(rows, &is_integer(&1.operation_id))
      refute Enum.any?(rows, &Map.has_key?(&1, :expectation))
      {export, _, _} = Scenario.recipe(123, 3)
      assert Enum.any?(export, &(&1.kind == :response and &1.response == :failure))
      {submit, _, _} = Scenario.recipe(123, 2)
      assert Enum.any?(submit, &(&1.kind == :submit))
      refute Enum.any?(submit, &(&1.kind == :response))
    end
  end
end
