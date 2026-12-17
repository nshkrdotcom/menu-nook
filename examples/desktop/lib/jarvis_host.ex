defmodule NookDesktop.JarvisHost do
  @moduledoc "Opt-in private desktop profile. No connection to diagnostic capture."
  require Logger
  import Bitwise, only: [band: 2]

  def configuration do
    installed_config()
  rescue
    _ ->
      Logger.warning("Private Jarvis profile unavailable; diagnostics remain enabled")
      :recovery_required
  end

  # Both installed launchers inherit LOCALAPPDATA. Explicit provisioning, not
  # merely presence of a build dependency, enables this profile.
  defp installed_config do
    with {:win32, _} <- :os.type(),
         local when is_binary(local) <- System.get_env("LOCALAPPDATA") do
      installed_config(Path.join(local, "Menu Nook/Jarvis"))
    else
      _ -> :setup_required
    end
  end

  defp installed_config(dir) do
    case File.lstat(Path.join(dir, "profile.json")) do
      {:ok, %{type: :regular}} -> {:ok, config!(Path.join(dir, "jarvis.sqlite3"))}
      {:error, :enoent} -> if File.exists?(dir), do: :recovery_required, else: :setup_required
      _ -> :recovery_required
    end
  end

  defp config!(path) do
    dir = Path.dirname(path)

    unless Path.type(path) == :absolute and File.dir?(dir),
      do: raise("Jarvis profile requires an existing absolute private directory")

    helper =
      Path.join(System.fetch_env!("LOCALAPPDATA"), "Programs/Menu Nook/menu-nook.exe")

    # Windows opens no private store until native validation succeeds.
    check_installation(path, helper, dir)

    settings =
      load_profile(helper, dir)

    {:ok, models} = NookDesktop.JarvisConfig.models(settings["model"])
    # Qualification is explicit and applies only to one exact configured tag.
    qualified =
      if Map.get(settings, "structured_review", false) and length(models) == 1,
        do: models,
        else: []

    config = %{
      path: path,
      dir: dir,
      git: settings["git"],
      model: settings["model"],
      models: models,
      auto_review: Map.get(settings, "auto_review", false),
      qualified_models: qualified,
      helper: helper,
      work_grant: Map.get(settings, "work_grant")
    }

    __MODULE__.JournalProfile.configured(config, settings)
  end

  def routes(nil), do: []

  def routes(model) when is_binary(model) do
    {:ok, models} = NookDesktop.JarvisConfig.models(model)
    NookDesktop.JarvisConfig.routes(models)
  end

  def routes(config) when is_map(config) do
    models =
      Map.get_lazy(config, :models, fn ->
        {:ok, names} = NookDesktop.JarvisConfig.models(config.model)
        names
      end)

    NookDesktop.JarvisConfig.routes(models, Map.get(config, :qualified_models, []))
  end

  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp load_profile(helper, dir) do
    with {:ok, data} <- __MODULE__.PrivateFiles.read(%{helper: helper}, dir, "profile"),
         true <- byte_size(data) <= 65_536,
         {:ok, %{"git" => git, "model" => model} = config} <- JSON.decode(data),
         true <-
           Enum.all?(
             Map.keys(config),
             &(&1 in ~w(git model auto_review structured_review work_grant journal_format exports editors context_model_digest hindsight source_purposes retain_desktop_activity continuous_sources))
           ) and
             config["journal_format"] == 1 and is_binary(git) and
             (is_nil(model) or is_binary(model)) and
             is_boolean(Map.get(config, "auto_review", false)) and
             is_boolean(Map.get(config, "structured_review", false)) and
             __MODULE__.Work.valid_grant?(Map.get(config, "work_grant")) do
      config
    else
      _ -> raise("Invalid Jarvis profile configuration")
    end
  end

  defp check_installation(path, helper, dir) do
    if match?({:win32, _}, :os.type()) do
      unless Path.basename(path) == "jarvis.sqlite3" and is_binary(helper) and
               __MODULE__.Process.run(helper, ["--jarvis-profile-check", dir]) == {:ok, "OK"},
             do: raise("Jarvis private profile validation failed")
    else
      unless match?(
               {:ok, %{type: :directory, mode: mode}} when band(mode, 0o077) == 0,
               File.lstat(dir)
             ),
             do: raise("Jarvis profile directory must be owner-only")
    end
  end
end

defmodule NookDesktop.JarvisHost.Supervisor do
  @moduledoc "Private profile, source workers and session supervision."
  use Supervisor
  alias NookDesktop.JarvisHost, as: H
  require Logger

  def start_link(config) do
    case Supervisor.start_link(__MODULE__, config) do
      {:ok, _} = result ->
        result

      _ ->
        Logger.warning("Private Jarvis runtime unavailable; diagnostics remain enabled")
        :ignore
    end
  end

  @impl true
  def init(%{journal_format: 1} = config), do: children(config)

  def init(%{helper: nil, exchange: exchange} = config) when is_function(exchange, 2),
    do: children(config)

  defp children(config) do
    children = [
      {Jarvis.Diagnostics, []},
      {H.DesktopTrace, config: config},
      {H.ProfileOwner, config},
      {DynamicSupervisor, strategy: :one_for_one, name: H.SourceSupervisor},
      {H.SourceManager, config},
      {H.EditorRelay, config},
      H.Session,
      {H.Activity, config}
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 3, max_seconds: 30)
  end
end
