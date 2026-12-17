defmodule NookDesktop.JarvisHost.WorkstationWindow do
  @moduledoc "Read only the enrolled foreground occurrence through the native consent checks."
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Core.Workstation

  def init(%{"kind" => kind, "target" => target} = selection, %{helper: helper}) do
    with true <- H.WorkstationTarget.valid?(kind, target),
         %{"occurrence" => id} <- target,
         {:ok, ctx} <-
           H.WorkstationProbe.context(
             selection,
             H.id(),
             id,
             if(kind == "notepad", do: "uia-text", else: "shell-com")
           ) do
      {:ok, %{helper: helper, kind: kind, id: id, ctx: ctx, due: nil, previous: nil}}
    else
      _ -> {:error, :unavailable}
    end
  end

  def next(%{due: nil} = s),
    do: {:ok, %{"gap" => "source_restart"}, %{s | due: System.monotonic_time(:millisecond)}}

  def next(s) do
    now = System.monotonic_time(:millisecond)

    if now < s.due do
      {:idle, s}
    else
      result = H.Process.run(s.helper, ["--jarvis-window-read", s.kind, s.id], timeout: 1000)
      capture(%{s | due: now + 1500}, result)
    end
  end

  defp capture(s, {:ok, bytes}) when byte_size(bytes) <= 16_384 do
    digest = Workstation.digest(bytes)

    cond do
      digest == s.previous -> {:idle, s}
      not String.valid?(bytes) or String.contains?(bytes, <<0>>) -> withheld(s)
      true -> emit(s, bytes, digest)
    end
  end

  defp capture(s, _), do: withheld(s)

  defp withheld(%{previous: :withheld} = s), do: {:idle, s}
  defp withheld(s), do: {:ok, %{"gap" => "withheld"}, %{s | previous: :withheld}}

  defp emit(%{kind: "notepad"} = s, bytes, digest) do
    ctx = put_in(s.ctx.fields["coverage"], "complete").ctx

    fields = %{
      "operation" => "revision",
      "window" => s.id,
      "document" => s.id,
      "revision" => digest
    }

    {:ok, H.WorkstationProbe.event(ctx, fields, bytes), %{s | previous: digest}}
  end

  defp emit(s, bytes, digest) do
    fields =
      case String.split(bytes, ":") do
        [folder] -> %{"operation" => "navigate", "folder" => folder}
        [folder, item] -> %{"operation" => "select", "folder" => folder, "view" => item}
      end

    ctx = put_in(s.ctx.fields["resource"], fields["folder"]).ctx
    {:ok, H.WorkstationProbe.event(ctx, Map.put(fields, "window", s.id)), %{s | previous: digest}}
  end
end
