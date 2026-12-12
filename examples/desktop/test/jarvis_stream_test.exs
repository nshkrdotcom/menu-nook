defmodule NookDesktop.JarvisStreamTest do
  use ExUnit.Case, async: true
  alias Nook.Provider.JarvisSocket
  alias NookDesktop.JarvisConfig

  @challenge String.duplicate("a", 32)
  @sample %{
    "type" => "jarvis.sample",
    "version" => 1,
    "sequence" => 1,
    "challenge" => @challenge,
    "epoch" => 1,
    "state" => "active"
  }

  test "dedicated sample admits only the exact challenge, sequence, epoch and coarse state" do
    assert {:ok, {1, "active"}} = JarvisSocket.validate_sample(@sample, 1, @challenge)
    assert {:error, :invalid_sample} = JarvisSocket.validate_sample(@sample, 2, @challenge)

    assert {:error, :invalid_sample} =
             JarvisSocket.validate_sample(@sample, 1, String.duplicate("b", 32))

    assert {:error, :invalid_sample} =
             JarvisSocket.validate_sample(Map.put(@sample, "epoch", -1), 1, @challenge)

    assert {:error, :invalid_sample} =
             JarvisSocket.validate_sample(Map.put(@sample, "state", "key"), 1, @challenge)

    assert {:error, :invalid_sample} =
             JarvisSocket.validate_sample(Map.put(@sample, "key", "x"), 1, @challenge)
  end

  test "model picker accepts only the configured local candidate tags" do
    assert {:ok, []} = JarvisConfig.models(nil)

    assert {:ok, ["qwen3:8b", "qwen3-vl:8b-instruct"]} =
             JarvisConfig.models("qwen3:8b, qwen3-vl:8b-instruct")

    assert {:ok, ["esc-qwen3:14b-nothink"]} = JarvisConfig.models("esc-qwen3:14b-nothink")
    assert {:error, :invalid_local_models} = JarvisConfig.models("qwen3:8b,qwen3:8b")
    assert {:error, :invalid_local_models} = JarvisConfig.models("qwen3:cloud")
    assert {:error, :invalid_local_models} = JarvisConfig.models("https://remote.invalid")
  end
end

if Code.ensure_loaded?(Jarvis) do
  defmodule NookDesktop.JarvisBridgeTest do
    use ExUnit.Case, async: false
    alias NookDesktop.JarvisBridge, as: Bridge

    test "serialized owner, pause epoch and reconnect maintain bounded history" do
      server = start_supervised!({Jarvis, sources: ["desktop"], projects: ["work"]})
      start_supervised!({Bridge, server: server, project: "work"})
      assert :ok = Bridge.open(self())

      assert {:ok, %{state: "active", brief: "none", commentary: ""}} =
               Bridge.sample(self(), 1, "active")

      assert {:error, :not_owner} =
               Task.await(Task.async(fn -> Bridge.sample(self(), 1, "active") end))

      assert {:ok, %{state: "paused"}} = Bridge.sample(self(), 2, "paused")

      assert {:ok, [%{"project_id" => "work", "reason" => "disconnect"}]} =
               Jarvis.activity_history(server, "work")

      assert {:ok, %{state: "active"}} = Bridge.sample(self(), 3, "active")
      assert {:ok, %{state: "idle"}} = Bridge.sample(self(), 3, "idle")
      assert :ok = Bridge.close(self())
      assert {:error, :not_owner} = Bridge.sample(self(), 3, "active")
      assert :ok = Bridge.open(self())
      assert {:ok, %{state: "paused"}} = Bridge.sample(self(), 0, "paused")
    end
  end
end
