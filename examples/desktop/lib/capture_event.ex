defmodule NookDesktop.CaptureEvent do
  @moduledoc "Presentation of generic dashboard capture events."
  import Bitwise

  @keys %{
    8 => "Backspace",
    9 => "Tab",
    13 => "Enter",
    16 => "Shift",
    17 => "Ctrl",
    18 => "Alt",
    19 => "Pause",
    20 => "Caps Lock",
    27 => "Esc",
    32 => "Space",
    33 => "Page Up",
    34 => "Page Down",
    35 => "End",
    36 => "Home",
    37 => "Left",
    38 => "Up",
    39 => "Right",
    40 => "Down",
    44 => "Print Screen",
    45 => "Insert",
    46 => "Delete",
    91 => "Left Win",
    92 => "Right Win",
    93 => "Menu",
    106 => "Numpad *",
    107 => "Numpad +",
    109 => "Numpad -",
    110 => "Numpad .",
    111 => "Numpad /",
    144 => "Num Lock",
    145 => "Scroll Lock",
    160 => "Left Shift",
    161 => "Right Shift",
    162 => "Left Ctrl",
    163 => "Right Ctrl",
    164 => "Left Alt",
    165 => "Right Alt",
    186 => "OEM ;",
    187 => "OEM =",
    188 => "OEM ,",
    189 => "OEM -",
    190 => "OEM .",
    191 => "OEM /",
    192 => "OEM `",
    219 => "OEM [",
    220 => "OEM \\",
    221 => "OEM ]",
    222 => "OEM '"
  }

  @buttons ~w(Left Right Middle X1 X2)
  @clipboard_formats [{1, "text"}, {2, "files"}, {4, "image"}, {8, "other"}]
  @clipboard_status %{
    0 => "metadata",
    1 => "captured",
    2 => "truncated",
    3 => "unavailable",
    4 => "superseded"
  }
  @modifiers [
    {2, "Ctrl", [17, 162, 163]},
    {4, "Alt", [18, 164, 165]},
    {1, "Shift", [16, 160, 161]},
    {8, "Win", [91, 92]}
  ]

  def normalize(%{"seq" => seq, "ts" => timestamp, "t" => type, "app" => app} = raw)
      when is_integer(seq) and is_integer(timestamp) and is_binary(type) and is_binary(app) do
    flags = Map.get(raw, "f", 0)
    a = Map.get(raw, "a", 0)
    b = Map.get(raw, "b", 0)
    c = Map.get(raw, "c", 0)
    d = Map.get(raw, "d", 0)

    if Enum.all?([flags, a, b, c, d], &is_integer/1) do
      id = System.unique_integer([:monotonic, :positive])

      title =
        case raw["title"] do
          value when is_binary(value) and value != "" -> value
          _ -> nil
        end

      event = %{
        id: id,
        seq: seq,
        timestamp: timestamp,
        utc_ms: raw["utc_ms"],
        type: type,
        app: app,
        title: title
      }

      [Map.merge(event, details(type, flags, a, b, c, d, title))]
    else
      []
    end
  end

  def normalize(_), do: []

  defp details("KEY", flags, vk, scan, _, mods, _) do
    key = key_name(vk)
    direction = if (flags &&& 1) == 0, do: "down", else: "up"
    mods = mods &&& 0xF
    prefixes = for {bit, name, keys} <- @modifiers, (mods &&& bit) != 0, vk not in keys, do: name
    chord = Enum.join(prefixes ++ [key], "+")

    %{
      key: key,
      mods: mods,
      direction: direction,
      detail: "#{chord} #{direction} · scan #{hex(scan)}"
    }
  end

  defp details("CLICK", flags, x, y, _, _, _) do
    buttons =
      for {button, index} <- Enum.with_index(@buttons),
          {direction, offset} <- [{"down", 0}, {"up", 1}],
          (flags &&& 1 <<< (2 * index + offset)) != 0,
          do: "#{button} #{direction}"

    %{buttons: buttons, x: x, y: y, detail: "#{Enum.join(buttons, ", ")} @ (#{x}, #{y})"}
  end

  defp details("WHEEL", flags, x, y, delta, _, _) do
    axis = if (flags &&& 0x0800) == 0, do: "Vertical", else: "Horizontal"
    %{delta: delta, x: x, y: y, detail: "#{axis} #{delta} @ (#{x}, #{y})"}
  end

  defp details("MOVE", _, x, y, dx, dy, _), do: %{detail: "(#{x}, #{y}) · Δ (#{dx}, #{dy})"}
  defp details("TITLE", _, _, _, _, _, title), do: %{detail: title || "Window title changed"}

  defp details(type, _, x, y, w, h, title) when type in ["FOCUS", "GEOM"] do
    geometry = "#{w} × #{h} @ (#{x}, #{y})"
    %{detail: if(title, do: "#{title} · #{geometry}", else: geometry)}
  end

  defp details("SESS", flags, session, _, _, _, _),
    do: %{detail: "Event #{flags} · session #{session}"}

  defp details("POWER", flags, _, _, _, _, _), do: %{detail: "Event #{hex(flags)}"}
  defp details("DISP", bpp, w, h, _, _, _), do: %{detail: "#{w} × #{h} · #{bpp} bpp"}

  defp details("CLIP", flags, sequence, mask, count, _, _) do
    formats = for {bit, name} <- @clipboard_formats, (mask &&& bit) != 0, do: name
    status = Map.get(@clipboard_status, flags, "unknown")
    sequence = sequence &&& 0xFFFFFFFF
    label = if formats == [], do: "Clipboard changed", else: Enum.join(formats, ", ")

    measure =
      cond do
        count < 0 -> ""
        (mask &&& 2) != 0 -> " · #{count} files"
        (mask &&& 1) != 0 -> " · #{count} UTF-8 bytes"
        true -> ""
      end

    %{
      clipboard: %{sequence: sequence, formats: formats, status: status, count: count},
      detail: "#{label} · #{status}#{measure} · clipboard ##{sequence}"
    }
  end

  defp details(_, flags, a, b, c, d, _), do: %{detail: "#{hex(flags)} · #{a}, #{b}, #{c}, #{d}"}

  defp key_name(vk) when vk in ?0..?9 or vk in ?A..?Z, do: <<vk>>
  defp key_name(vk) when vk in 96..105, do: "Numpad #{vk - 96}"
  defp key_name(vk) when vk in 112..135, do: "F#{vk - 111}"
  defp key_name(vk), do: Map.get(@keys, vk, "VK #{hex(vk)}")
  defp hex(number), do: "0x" <> Integer.to_string(number, 16)
end
