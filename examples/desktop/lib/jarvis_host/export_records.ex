defmodule NookDesktop.JarvisHost.ExportRecords do
  @moduledoc "Bounded decoders for explicitly enrolled, immutable local producer exports."
  @max_rows 256
  @max_chunk 16_384
  @max_time 9_223_372_036_854_775_806
  @chrome_epoch 11_644_473_600_000_000

  def decode(adapter, bytes) when is_binary(bytes) and byte_size(bytes) in 1..65_536 do
    with {:ok, json} <- JSON.decode(bytes),
         rows when is_list(rows) <- records(adapter, json),
         true <- length(rows) <= @max_rows,
         true <- Enum.uniq_by(rows, &{&1.key, &1.revision}) == rows do
      {:ok, rows}
    else
      _ -> {:error, :invalid_export}
    end
  rescue
    _ -> {:error, :invalid_export}
  catch
    :invalid_export -> {:error, :invalid_export}
  end

  def decode(_, _), do: {:error, :invalid_export}

  # ActivityWatch's native bucket export. Event IDs are local to the bucket;
  # heartbeat extensions change the revision without minting a new occurrence.
  defp records("activitywatch", %{"buckets" => buckets}) when is_map(buckets) do
    buckets
    |> Enum.sort()
    |> Enum.flat_map(fn {bucket, %{"events" => events}} ->
      true = id?(bucket) and is_list(events) and length(events) <= @max_rows

      Enum.map(events, fn %{
                            "id" => event,
                            "timestamp" => stamp,
                            "duration" => seconds,
                            "data" => data
                          } ->
        true =
          is_integer(event) and event >= 0 and is_number(seconds) and seconds >= 0 and
            seconds < 1_000_000_000

        time = utc!(stamp)

        fields =
          aw_data(data)
          |> Map.merge(%{"bucket" => bucket, "duration_us" => round(seconds * 1_000_000)})

        native = [bucket, event]

        row(native, time, fields, [], domain(native), 0, 0)
        |> Map.put(:resource, [bucket, fields["url"] || fields["application"] || "activity"])
      end)
    end)
    |> Enum.sort_by(&{&1.time, &1.key})
  end

  # Chromium's selected Bookmarks JSON, not a live browser database. No URLs
  # are opened. Folder ancestry is presentation context, not an execution ID.
  defp records("bookmark", %{"roots" => roots, "version" => 1}) when is_map(roots) do
    roots |> Enum.sort() |> Enum.flat_map(fn {_, node} -> bookmarks(node, [], 0) end)
  end

  # A deliberately closed run manifest. It identifies an imported report,
  # never grants authority to execute a command or verify an unrelated run.
  defp records("runner", %{
         "schema" => 1,
         "run" => run,
         "revision" => rev,
         "started_at" => stamp,
         "suites" => suites
       }) do
    true = id?(run) and id?(rev) and is_list(suites) and length(suites) <= @max_rows
    time = utc!(stamp)

    Enum.flat_map(suites, fn %{"name" => suite, "cases" => cases} ->
      true = text?(suite) and is_list(cases) and length(cases) <= @max_rows

      Enum.map(cases, fn %{"id" => key, "name" => name, "outcome" => outcome} = c ->
        true = id?(key) and text?(name) and outcome in ~w(passed failed skipped error unknown)

        fields = %{
          "run" => run,
          "case" => name,
          "outcome" => outcome,
          "suite" => suite,
          "revision" => rev
        }

        fields =
          add_duration(c, fields)

        native = [run, suite, key]
        row(native, time, fields, [], domain(native), 0, 0) |> Map.put(:resource, [suite, key])
      end)
    end)
  end

  # An immutable selected textual document; exact source byte ranges survive
  # chunking. Chunking never changes a native document revision.
  defp records("archive", %{
         "schema" => 1,
         "document_id" => doc,
         "revision" => rev,
         "format" => format,
         "text" => text
       }) do
    true =
      id?(doc) and id?(rev) and format in ~w(text markdown transcript) and is_binary(text) and
        String.valid?(text) and byte_size(text) > 0

    chunks(text, 0, [])
    |> Enum.map(fn {offset, content} ->
      fields = %{"format" => format, "offset" => offset}

      part = %{
        "key" => "text",
        "media" => "text/plain",
        "fidelity" => "source_text",
        "bytes" => Base.encode64(content),
        "extent" => [offset, offset + byte_size(content)]
      }

      # A chunk has a stable native key; all chunks of one revision share an
      # origin domain with nonoverlapping source ranges.
      r =
        row(
          [doc, offset],
          nil,
          fields,
          [part],
          domain(doc),
          offset,
          offset + byte_size(content) - 1
        )

      Map.merge(r, %{revision: digest([rev, r.revision]), resource: doc})
    end)
  end

  defp records(_, _), do: throw(:invalid_export)

  defp aw_data(%{"status" => status}) when status in ["afk", "not-afk"],
    do: %{"activity" => if(status == "afk", do: "afk", else: "active")}

  defp aw_data(%{"app" => app, "title" => title}) do
    true = id?(app) and text?(title)
    %{"application" => app, "title" => title}
  end

  defp aw_data(%{"url" => url, "title" => title}) do
    true = url?(url) and text?(title)
    %{"url" => url, "title" => title}
  end

  defp aw_data(_), do: throw(:invalid_export)

  defp bookmarks(_, _, depth) when depth > 16, do: throw(:invalid_export)

  defp bookmarks(%{"type" => "folder", "name" => name, "children" => nodes}, ancestors, depth) do
    true = text?(name) and is_list(nodes) and length(nodes) <= @max_rows
    Enum.flat_map(nodes, &bookmarks(&1, ancestors ++ [name], depth + 1))
  end

  defp bookmarks(%{"type" => "url", "name" => title, "url" => url} = node, ancestors, _) do
    key = Map.get(node, "guid", node["id"])
    folder = Enum.join(ancestors, "/")
    true = id?(key) and text?(title) and text?(folder) and url?(url)

    time =
      case node["date_added"] do
        value when is_binary(value) ->
          chrome_time(value)

        nil ->
          nil

        _ ->
          throw(:invalid_export)
      end

    [
      row(key, time, %{"title" => title, "url" => url, "folder" => folder}, [], domain(key), 0, 0)
      |> Map.put(:resource, url)
    ]
  end

  defp bookmarks(_, _, _), do: throw(:invalid_export)

  defp row(key, time, fields, parts, origin, first, last) do
    %{
      key: key,
      revision: digest([time, fields, parts]),
      time: time,
      fields: fields,
      parts: parts,
      origins: [[origin, first, last, nil, time, if(time, do: time + 1)]]
    }
  end

  defp chunks(<<>>, _, acc), do: Enum.reverse(acc)

  defp chunks(bytes, offset, acc) do
    size = boundary(bytes, min(byte_size(bytes), @max_chunk))
    <<part::binary-size(^size), rest::binary>> = bytes
    chunks(rest, offset + size, [{offset, part} | acc])
  end

  defp boundary(bytes, n) when n == byte_size(bytes), do: n

  defp boundary(bytes, n) do
    if Bitwise.band(:binary.at(bytes, n), 0xC0) == 0x80, do: boundary(bytes, n - 1), else: n
  end

  defp utc!(stamp) do
    {:ok, dt, _} = DateTime.from_iso8601(stamp)
    t = DateTime.to_unix(dt, :microsecond)
    true = t in 0..@max_time
    t
  end

  defp domain(key), do: digest(key)

  defp digest(term),
    do:
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic])),
        case: :lower
      )

  defp id?(s), do: is_binary(s) and byte_size(s) in 1..255 and text?(s)

  defp text?(s),
    do:
      is_binary(s) and byte_size(s) <= 4096 and String.valid?(s) and
        not String.contains?(s, <<0>>)

  defp url?(s) when is_binary(s) and byte_size(s) <= 2048 do
    match?(
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ["http", "https"] and is_binary(host),
      URI.new(s)
    )
  end

  defp url?(_), do: false

  defp add_duration(c, fields) do
    case Map.fetch(c, "duration_us") do
      {:ok, n} when is_integer(n) and n >= 0 and n <= @max_time ->
        Map.put(fields, "duration_us", n)

      :error ->
        fields

      _ ->
        throw(:invalid_export)
    end
  end

  defp chrome_time(value) do
    case Integer.parse(value) do
      {n, ""} when n > @chrome_epoch and n - @chrome_epoch <= @max_time -> n - @chrome_epoch
      {0, ""} -> nil
      _ -> throw(:invalid_export)
    end
  end
end
