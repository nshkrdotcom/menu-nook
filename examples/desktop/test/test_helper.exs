ExUnit.start(exclude: [:live, :slow, :hindsight])
{:ok, _} = Application.ensure_all_started(:phoenix)

if Mix.target() == :host do
  defmodule NookDesktop.ControlFixture do
    alias NookDesktop.JarvisHost, as: H

    import ExUnit.Assertions, only: [assert: 1]

    def checkout do
      assert match?({:win32, _}, :os.type())
      git = System.find_executable("git.exe") || raise "Git for Windows must be on PATH"
      helper = System.fetch_env!("NOOK_TEST_HELPER")
      dir = Path.join(System.tmp_dir!(), "nook-history-" <> H.id())
      repo = Path.join(dir, "repo")
      profile = Path.join(dir, "profile")
      hooks = Path.join(dir, "hooks")
      Enum.each([repo, profile, hooks], &File.mkdir_p!/1)
      ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)

      run = fn args ->
        {output, 0} =
          System.cmd(
            git,
            [
              "-C",
              repo,
              "-c",
              "core.hooksPath=" <> hooks,
              "-c",
              "commit.gpgsign=false",
              "-c",
              "core.autocrlf=false" | args
            ],
            stderr_to_stdout: true,
            env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "NUL"}]
          )

        String.trim(output)
      end

      run.(["init", "-b", "main"])

      config = %{
        dir: profile,
        path: Path.join(profile, "jarvis.sqlite3"),
        git: git,
        model: nil,
        helper: helper
      }

      {repo, config, run}
    end

    def local_model do
      {:ok, _} = Application.ensure_all_started(:ollixir)
      model = "qwen3:14b"
      digest = "6e23a45274aa3419b5d322185219cd5220a182bb78ff1aa6bd97040229fbaf97"

      {:ok, %{status: 200, body: %{"models" => models}}} =
        Req.get("http://127.0.0.1:11434/api/tags", redirect: false, retry: false)

      assert Enum.any?(models, &(&1["name"] == model and &1["digest"] == digest))

      {model, digest}
    end

    def digest(code),
      do: :crypto.hash(:sha256, code) |> binary_part(0, 16) |> Base.encode16(case: :lower)

    def pair(session \\ H.Session) do
      code = H.id()
      frame = %{boot: String.duplicate("b", 32), state: :disarmed, epoch: 1, pair: digest(code)}
      :ok = H.Session.observe(session, frame, nil)
      result = H.Session.pair(session, code)
      :ok = H.Session.observe(session, frame, nil)
      {:error, :unauthenticated} = H.Session.pair(session, code)
      result
    end

    # Subscribe before reading to cover a commit concurrent with the initial read.
    def await_commit(read, timeout) do
      id = make_ref()
      runtime = Process.whereis(NookDesktop.Jarvis)
      true = is_pid(runtime)

      :ok =
        :telemetry.attach(
          id,
          [:jarvis, :ledger, :committed],
          &__MODULE__.committed/4,
          {runtime, self(), id}
        )

      try do
        await_revision(read, id, System.monotonic_time(:millisecond) + timeout)
      after
        :telemetry.detach(id)
      end
    end

    def committed(_, _, %{instance: runtime}, {runtime, pid, id}), do: send(pid, id)
    def committed(_, _, _, _), do: :ok

    defp await_revision(read, id, deadline) do
      case read.() do
        nil ->
          remaining = max(deadline - System.monotonic_time(:millisecond), 0)

          receive do
            ^id -> await_revision(read, id, deadline)
          after
            remaining -> ExUnit.Assertions.flunk("expected ledger revision was never committed")
          end

        result ->
          result
      end
    end

    def exchange(code, parent) do
      boot = H.id()

      fn key, request ->
        ["J4", "H", host, seq, _, challenge, _, _, _] = String.split(request, " ")
        body = "J4 N #{host} #{seq} #{boot} #{challenge} 1 disarmed #{digest(code)}"
        send(parent, :poll_seen)
        {:ok, body <> " " <> H.Wire.mac(key, body) <> "\n"}
      end
    end
  end
end
