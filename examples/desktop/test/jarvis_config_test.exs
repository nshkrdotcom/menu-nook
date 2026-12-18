defmodule NookDesktop.JarvisConfigTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisConfig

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

