defmodule NookDesktop.JarvisHost.ExpiryClock do
  @moduledoc "Owner-confirmed UTC anchor, monotonic estimate, and independent protected floor."
  def preview(floor, wall, mono)
      when is_integer(floor) and is_integer(wall) and is_integer(mono) do
    %{
      floor: floor,
      candidate: wall,
      mono: mono,
      id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    }
  end

  def confirm(preview, wall, mono, tolerance) do
    elapsed = mono - preview.mono

    if elapsed in 0..60_000_000 and abs(wall - preview.candidate - elapsed) <= tolerance and
         preview.candidate >= preview.floor do
      {:ok,
       %{utc: preview.candidate, mono: preview.mono, proof: preview.id, tolerance: tolerance}}
    else
      {:error, :clock_uncertain}
    end
  end

  def effective(%{utc: utc, mono: anchor, tolerance: tolerance}, floor, wall, mono) do
    estimate = utc + mono - anchor

    if mono >= anchor and abs(wall - estimate) <= tolerance,
      do: {:ok, max(floor, estimate)},
      else: {:error, :clock_uncertain}
  end

  def effective(_, _, _, _), do: {:error, :clock_uncertain}
end
