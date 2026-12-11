defmodule NookDesktop.JarvisEditorEvidenceTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost.EditorEvidence

  @secret :binary.list_to_bin(Enum.to_list(0..31))
  @change %{
    buffer: "buf-4",
    revision: "session-3/rev-1",
    resource: "L/file-7",
    domain: "d4",
    position: 41,
    occurred_us: 1_000_000,
    text: "timeout=3"
  }

  if List.keymember?(Mix.Project.config()[:deps], :jarvis, 0) do
    test "the paired host builds the exact admitted editor representation from source values" do
      assert {:ok, %{item: item, identity: identity}} =
               EditorEvidence.prepare(@secret, "A", "S", @change)

      assert item.origins == [["d4", 41, 41, nil, 1_000_000, 1_000_001]]

      assert Base.encode16(identity.digest, case: :lower) ==
               "9c89b5acb15505b324eb89b84f740431799943bec8ced01df724d1f55408e51c"

      assert {:error, :invalid_text} =
               EditorEvidence.prepare(@secret, "A", "S", %{@change | text: <<255>>})
    end
  else
    test "the generic build reports the paired contract unavailable" do
      assert {:error, :unavailable} = EditorEvidence.prepare(@secret, "A", "S", @change)
    end
  end

  test "the adapter rejects oversized and extra fields" do
    assert {:error, :invalid_change} =
             EditorEvidence.prepare(@secret, "A", "S", Map.put(@change, :extra, false))

    assert {:error, :invalid_change} =
             EditorEvidence.prepare(@secret, "A", "S", %{
               @change
               | text: String.duplicate("a", 65_537)
             })
  end
end
