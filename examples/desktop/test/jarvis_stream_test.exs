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

