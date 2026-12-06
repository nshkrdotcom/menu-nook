defmodule NookDesktop.JarvisHost do
  @moduledoc "Opt-in private desktop profile. No connection to diagnostic capture."
  require Logger
  import Bitwise, only: [band: 2]
  @compile {:no_warn_undefined, [Jarvis, Inference.Client]}

  def children do
    case System.get_env("NOOK_JARVIS_DB") do
      nil -> installed_children()
      path -> [{__MODULE__.Supervisor, config!(path, nil)}]
    end
  rescue
    _ ->
      Logger.warning("Private Jarvis profile unavailable; diagnostics remain enabled")
      []
  end

  # Both installed launchers inherit LOCALAPPDATA. Explicit provisioning, not
  # merely presence of a build dependency, enables this profile.
  defp installed_children do
    with {:win32, _} <- :os.type(),
         local when is_binary(local) <- System.get_env("LOCALAPPDATA"),
         dir = Path.join(local, "Menu Nook/Jarvis"),
         true <- File.regular?(Path.join(dir, "profile.json")) do
      [{__MODULE__.Supervisor, config!(Path.join(dir, "jarvis.sqlite3"), dir)}]
    else
      _ -> []
    end
  end

  defp config!(path, installed) do
    unless Code.ensure_loaded?(Jarvis) and Code.ensure_loaded?(Exqlite.Sqlite3),
      do: raise("Jarvis profile requires an opt-in desktop release")

    dir = Path.dirname(path)
    unless Path.type(path) == :absolute and File.dir?(dir),
      do: raise("Jarvis profile requires an existing absolute private directory")

    helper =
      System.get_env("NOOK_JARVIS_NATIVE") ||
        if(installed, do: Path.join(System.fetch_env!("LOCALAPPDATA"), "Programs/Menu Nook/menu-nook.exe"))

    # Windows opens no private store until native validation succeeds.
    if match?({:win32, _}, :os.type()) do
      unless Path.basename(path) == "jarvis.sqlite3" and is_binary(helper) and __MODULE__.Process.run(helper, ["--jarvis-profile-check", dir]) == {:ok, "OK"},
        do: raise("Jarvis private profile validation failed")
    else
      unless match?({:ok, %{type: :directory, mode: mode}} when band(mode, 0o077) == 0, File.lstat(dir)),
        do: raise("Jarvis profile directory must be owner-only")
    end

    settings =
      if installed do
        with {:ok, data} <- File.read(Path.join(dir, "profile.json")),
             true <- byte_size(data) <= 4096,
             {:ok, %{"git" => git, "model" => model} = config} <- JSON.decode(data),
             true <- map_size(config) == 2 and is_binary(git) and (is_nil(model) or is_binary(model)) do
          config
        else
          _ -> raise("Invalid Jarvis profile configuration")
        end
      else
        %{"git" => System.get_env("NOOK_JARVIS_GIT"), "model" => System.get_env("NOOK_JARVIS_OLLAMA_MODEL")}
      end

    %{path: path, dir: dir, git: settings["git"], model: settings["model"], helper: helper}
  end

  def routes(nil), do: []
  def routes(model) do
    endpoint = "http://127.0.0.1:11434"
    client = Inference.Client.new!(adapter: Inference.Adapters.Ollixir, model: model,
      adapter_opts: [base_url: endpoint])
    [struct!(Jarvis.Cognition.Route, id: "ollama-local", mode: :local, client: client,
      destination: endpoint, account: "local", qualified?: true, structured?: false)]
  end

  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end

defmodule NookDesktop.JarvisHost.Supervisor do
  use Supervisor
  alias NookDesktop.JarvisHost, as: H
  @compile {:no_warn_undefined, Jarvis}
  require Logger

  def start_link(config) do
    case Supervisor.start_link(__MODULE__, config) do
      {:ok, _} = result -> result
      _ ->
        Logger.warning("Private Jarvis runtime unavailable; diagnostics remain enabled")
        :ignore
    end
  end

  @impl true
  def init(config) do
    children = [
      {H.Registry, config},
      %{id: Jarvis, start: {__MODULE__, :start_runtime, [config]}},
      H.Session,
      {H.Activity, config}
    ]
    Supervisor.init(children, strategy: :rest_for_one)
  end

  def start_runtime(config) do
    with {:ok, pid} <- Jarvis.start_link(name: NookDesktop.Jarvis, profile: "desktop", sources: ["desktop"],
      projects: H.Registry.startup_ids(), store: {Jarvis.Store.SQLite, config.path},
      executor: {H.Scanner, H.Registry}, routes: H.routes(config.model), source_ttl_ms: 15_000) do
      case recover_forgets(pid, H.Registry.pending_forgets()) do
        :ok -> {:ok, pid}
        _ ->
          GenServer.stop(pid, :normal)
          {:error, :pending_forget_recovery_failed}
      end
    end
  end

  defp recover_forgets(_, []), do: :ok
  defp recover_forgets(pid, ids) do
    with :ok <- Jarvis.pause(pid),
         :ok <- Enum.reduce_while(ids, :ok, fn id, :ok ->
           with :ok <- Jarvis.forget_project(pid, id), :ok <- H.Registry.remove(id) do
             {:cont, :ok}
           else
             _ -> {:halt, {:error, :forget_recovery_failed}}
           end
         end),
         :ok <- Jarvis.resume(pid) do
      :ok
    end
  end
end
