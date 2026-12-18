defmodule NookDesktop.JarvisWorkstationTest do
  use ExUnit.Case, async: true
  alias NookDesktop.JarvisHost, as: H
  alias Jarvis.Journal
  alias Jarvis.Journal.Database
  @id String.duplicate("a", 32)
  @env String.duplicate("b", 32)
  @key {"desktop", @id, "notepad"}
  @secret String.duplicate("c", 64)

  defp enrolled do
    H.ContinuousSources.enrollment(%{}, [
      %{
        "kind" => "notepad",
        "id" => @id,
        "binding" => @env,
        "target" => %{"application" => "notepad.exe", "environment" => "windows"}
      }
    ])
  end

  defp event do
    %{
      "id" => String.duplicate("d", 32),
      "occurred_us" => 20,
      "text" => "fixture unsaved revision",
      "fields" => %{
        "binding" => @id,
        "environment" => @env,
        "session" => "session-1",
        "resource" => "doc-1",
        "mechanism" => "uia-text",
        "coverage" => "complete",
        "operation" => "revision",
        "window" => "window-1",
        "document" => "doc-1",
        "revision" => "r1"
      }
    }
  end

  @tag :tmp_dir
  test "signed page crosses decoder and real journal; lost acknowledgement replays same original",
       %{tmp_dir: dir} do
    {[descriptor], grants, sources} = enrolled()
    spec = grants[@key].capture

    p =
      Map.merge(descriptor, %{
        profile: "p",
        store: "s",
        guard: "g",
        revision: 1,
        digest: :crypto.strong_rand_bytes(32),
        secret: :crypto.strong_rand_bytes(32),
        limits: Jarvis.Contracts.ProfileLimits.defaults(),
        available_bytes: fn -> {:ok, 4_294_967_296} end,
        db: nil
      })

    path = Path.join(dir, "journal.db")
    assert :ok = Database.create(path, p)
    on_exit(fn -> assert :ok = Database.seal(path) end)
    db = start_supervised!(%{id: Database, type: :supervisor, start: {Database, :open, [path]}})
    assert {:ok, p} = Journal.boot(%{p | db: db})
    assert {:ok, _} = Journal.arm(p)
    assert {:ok, cursor} = Journal.handoff(p)
    assert {:ok, bytes} = H.WorkstationPage.encode(@key, spec, cursor, event())
    assert {:ok, page} = H.RetainedPage.decode(bytes, @key, spec)
    assert {:ok, count} = Agent.start_link(fn -> 0 end)
    parent = self()

    exchange = fn key, request ->
      [body, proof] = :binary.split(request, "\n")
      assert H.Wire.mac(key, body) == proof
      ["JWS1", "H", binding, payload] = JSON.decode!(body)

      case List.last(binding) do
        "read" ->
          {:ok, H.ContinuousSource.signed_response(key, binding, "page", bytes)}

        "ack" ->
          assert payload["digest"] == Base.encode16(page.digest, case: :lower)
          send(parent, :ack_attempt)

          if Agent.get_and_update(count, &{&1, &1 + 1}) == 0,
            do: {:error, :timeout},
            else: {:ok, H.ContinuousSource.signed_response(key, binding, "committed")}
      end
    end

    source =
      Map.merge(sources[@key], %{
        boot: @id,
        epoch: 1,
        transport: %{key: @secret, session: @env, exchange: exchange}
      })

    assert {:ok, state} = H.ContinuousSource.init(source, @key, cursor)
    assert {:ok, ^bytes, state} = H.ContinuousSource.next(state, cursor, spec)
    refute_received :ack_attempt
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert {:ok, %{dispositions: [%{artifact: original}], next_seq: 2} = receipt} =
             Journal.admit(
               p,
               cursor.generation,
               page.first,
               page.previous,
               page.following,
               page.items,
               21,
               deadline
             )

    assert {:ok, _advanced} = Jarvis.Contracts.RetainedReceipt.advance(receipt, page, cursor)
    assert {:error, :ack_pending} = H.ContinuousSource.ack(state, page)
    assert_received :ack_attempt
    assert {:ok, ^bytes, state} = H.ContinuousSource.next(state, cursor, spec)

    assert {:ok, %{dispositions: [%{artifact: ^original}], next_seq: 2}} =
             Journal.admit(
               p,
               cursor.generation,
               page.first,
               page.previous,
               page.following,
               page.items,
               22,
               deadline
             )

    assert {:ok, _} = H.ContinuousSource.ack(state, page)
    assert_received :ack_attempt

    assert {:ok, %{records: [%{id: ^original, parts: parts}]}} =
             Journal.Corpus.page(p, "desktop", grants, %{
               from_us: 0,
               until_us: 100,
               cursor: nil,
               actor: @secret
             })

    assert Enum.any?(
             parts,
             &(&1.key == "text" and Base.decode64!(&1.bytes_base64) == event()["text"])
           )
  end

  test "a different source binding and unsigned or stale signed response cannot be admitted" do
    {_, grants, _} = enrolled()
    spec = grants[@key].capture
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert {:ok, _} = H.WorkstationPage.encode(@key, spec, cursor, event())

    assert {:error, :invalid_page} =
             H.WorkstationPage.encode(
               @key,
               spec,
               cursor,
               put_in(event(), ["fields", "binding"], "other")
             )

    binding = [@env, @id, 1, Tuple.to_list(@key), "nonce", "read"]
    raw = H.ContinuousSource.signed_response(@secret, binding, "empty")
    assert {:ok, "empty", ""} = H.ContinuousSource.response(@secret, binding, raw)
    assert {:error, _} = H.ContinuousSource.response(@secret, List.replace_at(binding, 2, 2), raw)
    assert {:error, _} = H.ContinuousSource.response(@secret, binding, "{}")
  end

  test "Watchexec notifications are scoped and use the same direct batch admission contract" do
    selection = %{"kind" => "ubuntu-files", "id" => @id, "binding" => @env,
      "target" => %{"environment" => "wsl", "distribution" => "fixture", "root" => "/home/fixture/project"}}
    {[_], grants, _} = H.ContinuousSources.enrollment([selection])
    key = {"desktop", @id, "ubuntu-files"}
    spec = grants[key].capture
    packet = %{"tags" => [%{"kind" => "fs", "simple" => "modify", "full" => "Modify(Data(Any))"},
      %{"kind" => "path", "absolute" => "/home/fixture/project/a.txt"},
      %{"kind" => "path", "absolute" => "/home/fixture/project-other/private.txt"},
      %{"kind" => "path", "absolute" => "/home/fixture/project/.env"},
      %{"kind" => "path", "absolute" => "/home/fixture/project/../secret.txt"}]}
    assert [event] = H.Watchexec.normalize(packet, selection, @env)
    assert event["fields"]["path"] == "a.txt"
    assert event["fields"]["operation"] == "modify"
    assert event["text"] == nil
    cursor = %{generation: 1, next_seq: 1, checkpoint: nil}
    assert {:ok, %{first: 1, last: 2, items: [_, item]}} =
      H.WorkstationPage.build(key, spec, cursor, [%{"gap" => "source_restart"}, event], "observed_by_host")
    assert item.fields["mechanism"] == "watchexec"
    assert item.fields["coverage"] == "partial"
  end
end
