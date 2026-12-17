defmodule NookDesktop.JarvisHost.WorkstationGit do
  @moduledoc "Minimal read-only Git status sampling on one explicitly enrolled local checkout."
  alias NookDesktop.JarvisHost, as: H

  def init(%{"kind" => "git", "id" => id, "binding" => binding,
      "target" => %{"environment" => "windows", "root" => root}}, %{git: git})
      when is_binary(git) do
    # Native qualification must additionally verify no reparse points in the
    # selected root's ancestors. No automatic root discovery or guest aliasing.
    if H.WorkstationTarget.valid?("git", %{"root" => root, "environment" => "windows"}) do
      {:ok, %{root: root, git: git, id: id, environment: binding, session: H.id(),
        resource: "repo-" <> id, previous: nil, due: nil, gap: true}}
    else
      {:error, :unavailable}
    end
  end
  def init(_, _), do: {:error, :unavailable}

  # A protected native locator check is REQUIRED before any actual read. Keep
  # live invocation disabled until the host supplies that verified capability.
  def next(%{gap: true} = s), do: {:ok, %{"gap" => "source_restart"}, %{s | gap: false}}
  def next(%{verified_root: true} = s) do
    now = System.monotonic_time(:millisecond)
    if is_integer(s.due) and now < s.due do
      {:idle, s}
    else
      next = %{s | due: now + 2_000}
      args = ["--no-optional-locks", "-c", "core.fsmonitor=false", "-C", s.root,
        "status", "--porcelain=v2", "--branch", "--untracked-files=no", "--ignore-submodules=all", "-z"]
      with {:ok, bytes} <- H.Process.run(s.git, args, timeout: 2_000),
           {:ok, status} <- parse_status(bytes) do
        if status == s.previous do
          {:idle, next}
        else
          fields = Map.merge(status, %{"binding" => s.id, "environment" => s.environment,
            "session" => s.session, "resource" => s.resource, "mechanism" => "git-porcelain-v2",
            "coverage" => "partial", "operation" => "status", "repository" => s.resource})
          event = %{"id" => H.id(), "occurred_us" => System.system_time(:microsecond), "fields" => fields, "text" => nil}
          {:ok, event, %{next | previous: status}}
        end
      else
        _ -> {:ok, %{"gap" => "unavailable"}, next}
      end
    end
  end
  def next(_), do: {:error, :unavailable}

  def parse_status(bytes) when is_binary(bytes) and byte_size(bytes) <= 262_144 do
    # porcelain -z uses NUL-terminated records; never retain filenames/arguments.
    if String.valid?(bytes) do
      lines = :binary.split(bytes, <<0>>, [:global])
      head = Enum.find_value(lines, fn line ->
        case line do
          "# branch.oid " <> oid -> if Regex.match?(~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/, oid), do: oid
          _ -> nil
        end
      end)
      branch = Enum.find_value(lines, fn line ->
        case line do
          "# branch.head " <> name when byte_size(name) <= 256 -> name
          _ -> nil
        end
      end)
      if branch do
        status = %{"dirty" => Enum.any?(lines, &String.starts_with?(&1, ["1 ", "2 ", "u ", "? "]))}
        status = if head, do: Map.put(status, "head", head), else: status
        {:ok, Map.put(status, "branch", branch)}
      else
        {:error, :invalid_status}
      end
    else
      {:error, :invalid_status}
    end
  end
  def parse_status(_), do: {:error, :invalid_status}
end
