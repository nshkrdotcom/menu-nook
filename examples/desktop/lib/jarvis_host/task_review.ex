defmodule NookDesktop.JarvisHost.TaskReview do
  @moduledoc "Owner-selected knowledge cut and effective time for a task review."

  @latest 9_223_372_036_854_775_807

  def bounds(%{"cut" => cut, "through" => through}, now) do
    with {:ok, ordinal} <- ordinal(cut),
         {:ok, until_us} <- instant(through, now) do
      {:ok, ordinal, until_us}
    else
      _ -> {:error, :invalid_query}
    end
  end

  def bounds(_, _), do: {:error, :invalid_query}

  defp ordinal(""), do: {:ok, @latest}

  defp ordinal(text) when is_binary(text) and byte_size(text) <= 19 do
    case Integer.parse(text) do
      {n, ""} when n in 0..@latest -> {:ok, n}
      _ -> :invalid
    end
  end

  defp ordinal(_), do: :invalid

  defp instant("", now), do: {:ok, now}

  defp instant(text, _) when is_binary(text) and byte_size(text) <= 40 do
    with {:ok, utc, _offset} <- DateTime.from_iso8601(text),
         do: {:ok, DateTime.to_unix(utc, :microsecond)}
  end

  defp instant(_, _), do: :invalid

  def time(nil), do: "undated"

  def time(us) do
    case DateTime.from_unix(us, :microsecond) do
      {:ok, instant} -> DateTime.to_iso8601(instant)
      _ -> "outside calendar range"
    end
  end

  def discovery(:owner_link), do: "Passage linked by you to the recalled task"
  def discovery(:semantic_candidate), do: "Found by memory search"
  def discovery(:lexical), do: "Found by local text search"

  def coverage(answer) do
    [
      "<p>",
      lexical_summary(answer.lexical_coverage),
      "</p>",
      memory_summary(answer.memory_coverage),
      case answer[:memory] do
        :unavailable ->
          "<p>Memory search is unavailable. Showing local search results only.</p>"

        :partial ->
          "<p>Memory coverage is partial. Only results with complete source references are shown. Local search is still available.</p>"

        _ ->
          []
      end
    ]
  end

  defp lexical_summary(:no_terms), do: "Enter a searchable word to find original evidence."
  defp lexical_summary(:within_budget), do: "The local search stayed within its result limit."

  defp lexical_summary(:limited),
    do: "Local results are limited. Narrow the search to see other matches."

  defp lexical_summary(:clock_uncertain),
    do: "Time-limited evidence is unavailable until the expiry clock is confirmed."

  defp memory_summary(nil), do: []

  defp memory_summary(%{
         eligible: total,
         queried: queried,
         matched: matched,
         failed: failed,
         skipped: skipped
       }) do
    [
      "<p>Memory search attempted ",
      escape(to_string(queried)),
      " of ",
      escape(to_string(total)),
      " eligible segments. ",
      escape(to_string(matched)),
      " returned source references. ",
      escape(to_string(failed)),
      " failed. ",
      escape(to_string(skipped)),
      " skipped.</p>"
    ]
  end

  def measurement(view) do
    [
      "<h2>Current work &middot; retained context</h2>",
      observation(view.measured),
      "<p>Latest measured record ",
      Integer.to_string(view.measured_through),
      ". Last accepted interpretation ",
      if(view.interpreted_through > 0,
        do: ["at record ", Integer.to_string(view.interpreted_through)],
        else: "unavailable"
      ),
      ".</p>",
      backlog(view.collecting, view.units)
    ]
  end

  defp observation(%{"kind" => kind, "occurred_us" => us} = measured) do
    label =
      case get_in(measured, ["fields", "role"]) do
        "invoke" -> "Button invoked"
        "blocker" -> "Control reported a blocker"
        "queue_ack" -> "Control reported queued"
        _ -> escape(kind)
      end

    ["<p>", label, " &middot; ", time(us), "</p>"]
  end

  defp observation(_), do: "<p>No eligible measured context.</p>"

  defp backlog(nil, _), do: "<p>Interpretation counts are restricted.</p>"

  @coverage [
    {"pending", "pending interpretation"},
    {"processed", "interpreted"},
    {"partial", "in partially interpreted groups"},
    {"unavailable", "unavailable for interpretation"},
    {"excluded", "excluded from interpretation"}
  ]

  defp backlog(collecting, units) do
    [
      if(collecting > 0,
        do: ["<p>", quantity(collecting, "observation"), " collecting.</p>"],
        else: []
      ),
      for {state, label} <- @coverage, unit = units[state] do
        [
          "<p>",
          quantity(unit.observations, "observation"),
          " ",
          label,
          " (",
          quantity(unit.groups, "group"),
          ").",
          failure(unit.failed),
          "</p>"
        ]
      end
    ]
  end

  defp quantity(1, noun), do: ["1 ", noun]
  defp quantity(count, noun), do: [Integer.to_string(count), " ", noun, "s"]

  defp failure(0), do: []

  defp failure(count),
    do: [" The last interpretation attempt failed for ", quantity(count, "observation"), "."]

  def title(task) do
    fields = Map.new(task.claims, &{&1.field, &1.value["value"]})
    label = fields["objective"] || fields["activity"] || fields["blocker"] || "Task"

    [
      escape(String.slice(label, 0, 120)),
      " &middot; ",
      escape(task.status),
      " &middot; ",
      escape(String.slice(task.id, 0, 8))
    ]
  end

  def guidance(:check_queue),
    do:
      "<p>Check the queue for an outcome before retrying. The acknowledgement cited under activity leaves completion unknown.</p>"

  def guidance(:review_resource),
    do:
      "<p>Start with the passage you linked under resource. It is the most recent evidence for this task. Check the outcome before repeating the action.</p>"

  def guidance(:closed),
    do: "<p>The owner marked this task completed or abandoned. No next action is suggested.</p>"

  def guidance(:waiting),
    do:
      "<p>The owner marked this task as waiting. Check whether the reason for waiting still applies.</p>"

  def guidance(:insufficient),
    do:
      "<p>The available evidence does not establish a next action. Review the latest outcome and any owner corrections.</p>"

  def resumption(%{revision: revision, claims: items, guidance: next}) do
    {latest, earlier} = Enum.split_with(items, &(&1.value["revision"] == revision))

    [
      "<h2>Where to resume</h2>",
      guidance(next),
      "<h2>What changed in this revision</h2>",
      if(latest == [],
        do: "<p>No current claim comes from this revision.</p>",
        else: claims(latest)
      ),
      if(earlier == [],
        do: [],
        else: ["<h2>Evidence from earlier revisions</h2>", claims(earlier)]
      )
    ]
  end

  def claims(items) do
    Enum.map(items, fn %{field: field, value: value} = claim ->
      basis = if value["basis"] == "owner_declared", do: "owner declaration", else: "inferred"

      [
        "<p><strong>",
        escape(field),
        "</strong> (",
        basis,
        ") ",
        escape(value["value"]),
        "</p>",
        Enum.map(Map.get(claim, :excerpts, []), &excerpt/1)
      ]
    end)
  end

  defp excerpt(%{extent: [lo, hi]} = item) do
    [
      "<details><summary>",
      escape(item.kind),
      " &middot; ",
      time(item.occurred_us),
      "</summary><p>",
      escape(item.id),
      " &middot; ",
      escape(item.fidelity),
      " &middot; ",
      escape(item.part),
      " bytes [",
      Integer.to_string(lo),
      ", ",
      Integer.to_string(hi),
      ")</p><pre>",
      escape(item.bytes),
      "</pre></details>"
    ]
  end

  def questions(items) do
    Enum.map(items, fn q ->
      [
        "<p>",
        escape(q.value["text"]),
        " &mdash; missing ",
        escape(q.value["missing_fact"]),
        " (",
        time(q.effective_us),
        ")</p>"
      ]
    end)
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
