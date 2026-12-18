defmodule NookDesktop.JarvisHost.ContinuousSources do
  @moduledoc "Opt-in current-profile streams; no model-initiated capture or root selection."
  alias NookDesktop.JarvisHost, as: H

  def representation(kind) when kind in ~w(windows-files ubuntu-files), do: {:ok, "filesystem.events"}
  def representation(kind) when kind in ~w(windows-processes ubuntu-processes), do: {:ok, "process.events"}
  def representation(_), do: :error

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
        wire: wire_bound(elem(key, 2)),
        decoded: 131_072,
        items: 32
      }

      grant = %{capture: spec, retain: true, owner_display: true, extract: true}

      {ds ++ [descriptor], Map.put(gs, key, grant),
       Map.put(ss, key, Map.put(source, :config, Map.take(config, [:dir, :helper])))}
    end)
  end

  defp wire_bound(kind) when kind in ~w(windows-processes ubuntu-processes), do: H.NativeProcess.max_bytes()
  defp wire_bound("ubuntu-files"), do: H.JournalWatch.max_bytes()
  # Watchexec remains a best-effort streaming source, not a raw mailbox bound.
  defp wire_bound("windows-files"), do: 65_536

  defp selection!(%{"kind" => kind, "id" => id, "binding" => binding} = s)
       when kind in ~w(windows-files ubuntu-files windows-processes ubuntu-processes) and map_size(s) == 4 do
    true = Regex.match?(~r/\A[0-9a-f]{32}\z/, id) and Regex.match?(~r/\A[0-9a-f]{32}\z/, binding)
    true = Enum.all?(Map.keys(s), &(&1 in ~w(kind id binding target)))
    true = H.WorkstationTarget.valid?(kind, s["target"])
    {:ok, rep} = representation(kind)
    {{"desktop", id, kind}, "workstation", id, rep, %{selection: s}}
  end

end
