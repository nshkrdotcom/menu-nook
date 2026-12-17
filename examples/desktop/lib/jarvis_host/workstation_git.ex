defmodule NookDesktop.JarvisHost.WorkstationGit do
  @moduledoc "Minimal read-only Git status sampling on one explicitly enrolled local checkout."
  alias NookDesktop.JarvisHost, as: H

  def init(
        %{
          "kind" => "git",
          "id" => id,
          "binding" => binding,
          "target" => %{"environment" => "windows", "root" => root}
        },
        %{git: git, helper: helper}
      )
      when is_binary(git) do
    if H.WorkstationTarget.valid?("git", %{"root" => root, "environment" => "windows"}) do
      {:ok,
       %{
         root: root,
         helper: helper,
         git: git,
         id: id,
         environment: binding,
         session: H.id(),
         resource: Jarvis.Core.Workstation.digest(JSON.encode!(["windows", nil, root, nil])),
         previous: nil,
         due: nil,
         gap: true
       }}
    else
      {:error, :unavailable}
    end
  end

  def init(_, _), do: {:error, :unavailable}

  def next(%{gap: true} = s), do: {:ok, %{"gap" => "source_restart"}, %{s | gap: false}}

  def next(%{helper: helper} = s) do
    now = System.monotonic_time(:millisecond)

    if is_integer(s.due) and now < s.due do
      {:idle, s}
    else
      next = %{s | due: now + 2_000}

      args = [
        "--no-optional-locks",
        "-c",
        "core.fsmonitor=false",
        "-C",
        s.root,
        "status",
        "--porcelain=v2",
        "--branch",
        "--no-renames",
        "--untracked-files=no",
        "--ignore-submodules=all",
        "-z"
      ]

      with {:ok, "OK"} <- H.Process.run(helper, ["--jarvis-checkout", s.root], timeout: 1000),
           {:ok, bytes} <- H.Process.run(s.git, args, timeout: 2_000),
           {:ok, status} <- parse_status(bytes) do
        report(next, status)
      else
        _ -> {:ok, %{"gap" => "unavailable"}, next}
      end
    end
  end

  def next(_), do: {:error, :unavailable}

  defp report(%{previous: status} = s, status), do: {:idle, s}

  defp report(s, status) do
    fields =
      Map.merge(status, %{
        "binding" => s.id,
        "environment" => s.environment,
        "session" => s.session,
        "resource" => s.resource,
        "mechanism" => "git-porcelain-v2",
        "coverage" => "partial",
        "operation" => "status",
        "repository" => s.resource
      })

    event = %{
      "id" => H.id(),
      "occurred_us" => System.system_time(:microsecond),
      "fields" => fields,
      "text" => nil
    }

    {:ok, event, %{s | previous: status}}
  end

  def parse_status(bytes) when is_binary(bytes) and byte_size(bytes) <= 262_144 do
    lines = :binary.split(bytes, <<0>>, [:global])

    with true <- String.valid?(bytes),
         name when is_binary(name) <- Enum.find_value(lines, &branch/1) do
      status = %{
        "branch" => name,
        "dirty" => Enum.any?(lines, &String.starts_with?(&1, ["1 ", "2 ", "u ", "? "]))
      }

      head = Enum.find_value(lines, &oid/1)
      {:ok, if(head, do: Map.put(status, "head", head), else: status)}
    else
      _ -> {:error, :invalid_status}
    end
  end

  def parse_status(_), do: {:error, :invalid_status}

  defp branch("# branch.head " <> name) when byte_size(name) <= 256, do: name
  defp branch(_), do: nil

  defp oid("# branch.oid " <> oid),
    do: if(Regex.match?(~r/\A[0-9a-f]{40}([0-9a-f]{24})?\z/, oid), do: oid)

  defp oid(_), do: nil
end
