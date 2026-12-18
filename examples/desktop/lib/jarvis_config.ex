defmodule NookDesktop.JarvisConfig do
  @moduledoc false
  @endpoint "http://127.0.0.1:11434"
  @models ["qwen3:8b", "qwen3:14b", "qwen3-vl:8b-instruct", "esc-qwen3:14b-nothink"]

  def models(nil), do: {:ok, []}

  def models(value) when is_binary(value) do
    names = value |> String.split(",") |> Enum.map(&String.trim/1)

    if names != [] and Enum.uniq(names) == names and Enum.all?(names, &(&1 in @models)),
      do: {:ok, names},
      else: {:error, :invalid_local_models}
  end

  def routes(names, structured_models \\ []) do
    names
    |> Enum.with_index(1)
    |> Enum.map(fn {model, index} ->
      client =
        Inference.Client.new!(
          adapter: Inference.Adapters.Ollixir,
          model: model,
          adapter_opts: [base_url: @endpoint]
        )

      struct!(Jarvis.Cognition.Route,
        id: "ollama-local-#{index}",
        mode: :local,
        client: client,
        destination: @endpoint,
        account: "local",
        # Static local route authorization, not a successful inference probe.
        qualified?: true,
        structured?: model in structured_models
      )
    end)
  end

  def project(nil), do: {:ok, nil}

  def project(value) do
    if Jarvis.Contract.id?(value), do: {:ok, value}, else: {:error, :invalid_project}
  end
end
