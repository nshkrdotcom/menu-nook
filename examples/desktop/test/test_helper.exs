ExUnit.start(exclude: [:live, :slow, :hindsight, :activity_lab_qualification])
{:ok, _} = Application.ensure_all_started(:phoenix)

if Mix.target() == :host do
  defmodule NookDesktop.ControlFixture do
    alias NookDesktop.JarvisHost, as: H

    import ExUnit.Assertions, only: [assert: 1]

    def counts, do: String.duplicate("00000000", 21) <> " " <> String.duplicate("0", 112)

    def tail("card", value), do: value
    def tail(_, value), do: value <> " " <> counts()

    def local_model do
      {:ok, _} = Application.ensure_all_started(:ollixir)
      model = "qwen3:14b"
      digest = "6e23a45274aa3419b5d322185219cd5220a182bb78ff1aa6bd97040229fbaf97"

      {:ok, %{status: 200, body: %{"models" => models}}} =
        Req.get("http://127.0.0.1:11434/api/tags", redirect: false, retry: false)

      assert Enum.any?(models, &(&1["name"] == model and &1["digest"] == digest))

      {model, digest}
    end

    def desktop(session \\ H.Session) do
      frame = %{boot: H.id(), state: :disarmed, epoch: 1}
      :ok = H.Session.observe(session, frame, nil)
      {:ok, browser, _} = H.Session.open(session)
      {:ok, browser}
    end

  end
end
