defmodule NookDesktop.JarvisHost.WorkstationTarget do
  @moduledoc "Protected profile selections; external payloads cannot choose targets."

  def valid?(kind, %{"root" => root, "environment" => env} = t)
      when kind == "windows-files" and map_size(t) == 2,
      do: env == "windows" and windows_root?(root)

  def valid?("ubuntu-files", %{"root" => root,
                              "environment" => "wsl", "distribution" => distro} = t)
      when map_size(t) == 3,
      do: linux_root?(root) and identifier?(distro)

  # Windows native termination records have no CWD. This is an explicit
  # account-scoped enrollment, with a project root for optional classification;
  # it must never be presented as a project-only acquisition grant.
  def valid?("windows-processes", %{"environment" => "windows", "account" => account,
      "sid" => sid, "project_root" => root} = t) when map_size(t) == 4 do
    is_binary(account) and byte_size(account) in 3..256 and
      Regex.match?(~r/\A[^\\\x00-\x1f]+\\[^\\\x00-\x1f]+\z/, account) and
      is_binary(sid) and byte_size(sid) <= 184 and Regex.match?(~r/\AS-1-(?:[0-9]+-)*[0-9]+\z/, sid) and
      windows_root?(root)
  end

  def valid?("ubuntu-processes", %{"root" => root, "environment" => "wsl",
      "distribution" => distro, "uid" => uid} = t) when map_size(t) == 4,
    do: linux_root?(root) and identifier?(distro) and is_integer(uid) and uid in 1..4_294_967_295

  def valid?(_, _), do: false

  defp windows_root?(s) when is_binary(s) and byte_size(s) <= 1024,
    do: Regex.match?(~r/\A[A-Za-z]:[\\\/].+\z/, s) and no_parent?(String.replace(s, "\\", "/"))

  defp windows_root?(_), do: false

  defp linux_root?(s) when is_binary(s) and byte_size(s) <= 1024,
    do:
      Regex.match?(~r{\A/home/[^/]+/[^/].*\z}, s) and
        no_parent?(s)

  defp linux_root?(_), do: false

  defp no_parent?(s),
    do:
      not String.contains?(s, <<0>>) and not Enum.any?(String.split(s, "/"), &(&1 in [".", ".."]))

  defp identifier?(s),
    do: is_binary(s) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/, s)
end
