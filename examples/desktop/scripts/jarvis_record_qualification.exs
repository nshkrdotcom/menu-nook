# Trusted operator qualification producer. Runs only after actual gates pass,
# while the installed provider is stopped and a private backup exists.
alias NookDesktop.JarvisHost, as: H
for app <- [:jarvis, :exqlite, :ollixir], do: {:ok, _} = Application.ensure_all_started(app)
{:ok, config} = H.configuration()
if Map.get(config, :journal_format) == 1, do: raise("Historical checkout fixture is not a current-format qualification or administration entry point")
{:ok, diagnostics} = Jarvis.Diagnostics.start_link([])
{:ok, registry} = H.Registry.start_link(config)
try do
  input = JSON.decode!(System.fetch_env!("NOOK_JARVIS_QUALIFICATION_RECEIPTS"))
  true = is_list(input) and length(input) == 2
  policy = H.Registry.checkout_policy()
  if policy.paused do
    IO.puts("QUALIFICATION_RECEIPTS_SKIPPED: persistent pause preserved")
  else
    {:ok, runtime} = H.Supervisor.start_runtime(config)
    try do
      :ok = Jarvis.configure_checkout(runtime, policy.projects)
      {:ok, generation} = Jarvis.connect_source(runtime, "checkout")
      projects = H.Registry.projects()
      rows = Enum.flat_map(input, fn row ->
        true = Jarvis.Contract.keys?(row, ~w(path commit check run_id))
        true = Jarvis.Observation.revision?(row["commit"]) and Jarvis.Contract.id?(row["run_id"])
        true = row["check"] in ~w(jarvis_release_quality menu_nook_product_qualification)
        key = fn path -> path |> Path.expand() |> String.replace("\\", "/") |> String.downcase() end
        project = Enum.find(policy.projects, &(is_binary(projects[&1]) and key.(projects[&1]) == key.(row["path"])))
        if project do
          {:ok, _root, _config, facts, []} = H.Scanner.history(project, row["commit"], H.Registry, row["commit"])
          text = "Trusted qualification receipt: " <> row["check"] <> " passed for exact committed revision " <> row["commit"] <> ". This records executed gates, not correctness of untested behavior."
          digest = Base.encode16(:crypto.hash(:sha256, text), case: :lower)
          sample = %{"application" => nil, "resource_id" => Jarvis.Contract.digest({project, row["run_id"], row["check"]}),
            "label" => "Executed qualification", "revision" => digest, "text" => text, "scan" => facts,
            "representation" => "verification", "complete" => true, "content_sha256" => digest,
            "commit" => row["commit"], "check" => row["check"], "outcome" => "passed", "run_id" => row["run_id"]}
          [%{project_id: project, sample: sample}]
        else
          []
        end
      end)
      if rows != [] do
        batch = rows |> Enum.with_index(1) |> Enum.map(fn {data, sequence} ->
          %Jarvis.Observation{source_id: "checkout", generation: generation, sequence: sequence, kind: :checkout_verification, data: data}
        end)
        :ok = Jarvis.ingest_batch(runtime, batch)
      end
      :ok = Jarvis.disconnect_source(runtime, "checkout", generation)
      IO.puts("QUALIFICATION_RECEIPTS_RETAINED=#{length(rows)}")
    after
      GenServer.stop(runtime, :normal, 10_000)
    end
  end
after
  H.Trace.print()
  GenServer.stop(registry)
  GenServer.stop(diagnostics)
end
