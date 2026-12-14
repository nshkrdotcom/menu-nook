if Mix.target() == :host do
  defmodule NookDesktop.ActivityLabTest do
    use ExUnit.Case, async: true
    alias NookDesktop.JarvisHost.ActivityLab.{ReplayReader, Scenario}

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
