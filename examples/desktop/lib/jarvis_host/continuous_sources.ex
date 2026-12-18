defmodule NookDesktop.JarvisHost.ContinuousSources do
  @moduledoc "Opt-in current-profile streams; no model-initiated capture or root selection."
  alias NookDesktop.JarvisHost, as: H

  @native %{
    "uia" => {"desktop", "native-content", "uia", "desktop", "desktop", "desktop.content"},
    "vision" => {"desktop", "native-vision", "frame", "desktop", "desktop", "desktop.visual"},
    "audio" => {"desktop", "native-audio", "audio", "audio", "audio", "audio.chunks"}
  }

  def enrollment(selections), do: enrollment(%{}, selections)

  def enrollment(config, selections) when is_list(selections) and length(selections) <= 24 do
    Enum.reduce(selections, {[], %{}, %{}}, fn selection, {ds, gs, ss} ->
      {key, adapter, locator, representation, source} = selection!(selection)
      false = Enum.any?(Map.keys(gs), &(elem(&1, 1) == elem(key, 1)))
      # Only capture, retain, display, extract are enrolled here. Interpretation,
      # answering and projection remain separately selected source purposes.
      descriptor =
        H.JournalProfile.descriptor(
          key,
          adapter,
          locator,
          representation,
          ~w(capture retain owner_display extract)
        )

      spec = %{
        scope: elem(key, 0),
        locator: locator,
        representation: representation,
        wire: 65_536,
        decoded: 131_072,
        items: if(selection["kind"] in ~w(ubuntu-files windows-files windows-processes ubuntu-processes), do: 32, else: 4)
      }

      grant = %{capture: spec, retain: true, owner_display: true, extract: true}

      {ds ++ [descriptor], Map.put(gs, key, grant),
       Map.put(ss, key, Map.put(source, :config, Map.take(config, [:dir, :helper, :git])))}
    end)
  end

  defp selection!(%{"kind" => kind, "id" => id, "binding" => binding} = s)
       when kind != "wsl" and map_size(s) == 4 do
    true = Regex.match?(~r/\A[0-9a-f]{32}\z/, id) and H.Wire.id?(binding)
    true = Enum.all?(Map.keys(s), &(&1 in ~w(kind id binding target)))
    true = H.WorkstationTarget.valid?(kind, s["target"])
    {:ok, rep} = Jarvis.Core.Workstation.representation(kind)
    {{"desktop", id, kind}, "workstation", id, rep, %{adapter: H.ContinuousSource, selection: s}}
  end

  defp selection!(%{"kind" => "wsl", "id" => id, "binding" => binding} = s)
       when map_size(s) == 3 do
    true = H.Wire.id?(id) and H.Wire.id?(binding)

    {{"desktop", id, "guest"}, "workspace", id, "workspace.events",
     %{adapter: H.ContinuousSource, selection: s}}
  end

  defp selection!(%{"kind" => kind, "target" => target} = s) when map_size(s) == 2 do
    true = H.Wire.id?(target)
    {scope, source, stream, adapter, locator, rep} = Map.fetch!(@native, kind)
    {{scope, source, stream}, adapter, locator, rep, %{adapter: H.ContinuousSource, selection: s}}
  end
end
