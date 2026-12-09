if Code.ensure_loaded?(Jarvis) and Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule NookDesktop.JarvisCheckoutSourceTest do
    use ExUnit.Case, async: false
    alias NookDesktop.JarvisHost, as: H

    test "history preserves first-parent order and rejects discontinuities" do
      a = String.duplicate("a", 40)
      b = String.duplicate("b", 40)
      c = String.duplicate("c", 40)
      assert {:ok, [{^a, nil}, {^b, ^a}, {^c, ^b}]} = H.Scanner.parse_history("#{c} #{b}\n#{b} #{a}\n#{a}\n", nil)
      assert {:ok, [{^b, ^a}, {^c, ^b}]} = H.Scanner.parse_history("#{b} #{a}\n#{c} #{b}\n", a)
      assert {:error, :history_discontinuity} = H.Scanner.parse_history("#{c} #{a}\n", b)
      assert {:error, :invalid_history} = H.Scanner.parse_history("#{c} #{a}", a)
      assert {:ok, ^c} = H.Scanner.parse_head("# branch.oid #{c}\0# branch.head main\0")
      assert :ok = H.Scanner.history_tip([{c, b}], b, c)
      assert {:error, :history_discontinuity_or_changed} = H.Scanner.history_tip([], c, b)
    end

    test "ordinary projection never displays timing-only commentary" do
      assert [] == H.Product.records(%{"interpretations" => [%{"status" => "accepted", "context" => %{"purpose" => "interpret_episode"}}]})
      assert H.Product.message(%{model_available: false}) =~ "unavailable"
    end
  end
end
