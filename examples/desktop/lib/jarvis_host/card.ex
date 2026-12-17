defmodule NookDesktop.JarvisHost.Card do
  @moduledoc "Versioned, bounded plain-text presentation; not an action or a display receipt."

  defp latest(view) do
    rows = Map.get(view, "interpretations", [])

    accepted =
      Enum.find(rows, fn row ->
        row["status"] == "accepted" and is_nil(row["correction"]) and
          is_binary(get_in(row, ["result", "summary", "text"])) and
          is_list(get_in(row, ["result", "summary", "evidence_ids"])) and
          get_in(row, ["context", "purpose"]) != "interpret_work"
      end)

    %{latest: List.first(rows), accepted: accepted}
  end

  def snapshot(project, label, card, recording?, world \\ %{}) do
    %{latest: latest, accepted: accepted} = latest(world)

    state =
      card_status(recording?, card, latest, accepted)

    body = if recording?, do: world_text(world) <> text(card), else: ""

    data = %{
      project: project,
      label: clip(label || "", 128),
      state: state,
      review_revision: if(recording? and card["scope"], do: card["revision"], else: nil),
      text: clip(body, 3400)
    }

    Map.put(data, :revision, digest(data))
  end

  def rearm do
    data = %{project: nil, label: "", state: "rearm", review_revision: nil, text: ""}
    Map.put(data, :revision, digest(data))
  end

  def world_text(view) do
    %{latest: latest, accepted: accepted} = latest(view)

    if latest do
      heading =
        "World model (local interpretation, not verified fact)\nLatest: " <>
          latest["status"] <>
          if(latest["reason"], do: " (" <> latest["reason"] <> ")", else: "")

      summary =
        if accepted do
          item = accepted["result"]["summary"]
          questions = get_in(accepted, ["result", "questions"]) || []
          hypotheses = get_in(accepted, ["result", "hypotheses"]) || []
          context = accepted["context"] || %{}

          "\nModel: " <>
            (get_in(accepted, ["route", "model"]) || "unknown") <>
            "\nTrigger: " <>
            (context["purpose"] || "unknown") <>
            "\n" <>
            clip(item["text"], 512) <>
            "\nEvidence: " <>
            Enum.join(item["evidence_ids"], ", ") <>
            Enum.map_join(
              Enum.take(hypotheses, 1),
              "",
              &("\nTentative: " <> clip(&1["text"], 256))
            ) <>
            Enum.map_join(
              Enum.take(questions, 1),
              "",
              &("\nOpen question: " <> clip(&1["text"], 256))
            )
        else
          "\nNo accepted interpretation yet."
        end

      clip(heading <> summary, 1600) <> "\n\n"
    else
      ""
    end
  end

  def text(card) do
    previous =
      case card["checkpoint"] do
        %{"text" => text} -> "Last approved checkpoint:\n" <> clip(text, 700) <> "\n\n"
        _ -> ""
      end

    case card["deterministic"] do
      %{} = facts ->
        result = card["result"]

        model =
          if result,
            do:
              "\n\nModel suggestion (not verified):\n" <>
                result["handoff"] <>
                "\nNext: " <> result["next_step"],
            else: ""

        reason = get_in(card, ["job", "reason"])

        lines =
          Enum.map_join(facts["facts"], "\n", fn f ->
            metadata =
              Enum.find(card["evidence"] || [], &(&1["id"] == List.first(f["evidence_ids"])))

            origin =
              metadata_label(metadata)

            "[" <> Enum.join(f["evidence_ids"], ", ") <> "] " <> f["text"] <> origin
          end)

        previous <>
          "Pick up where you left off\n" <>
          facts["handoff"] <>
          "\n" <>
          "Next: " <>
          facts["next_step"] <>
          "\n\nObserved evidence:\n" <>
          lines <>
          "\nCoverage: " <>
          facts["coverage_reason"] <>
          "\nReview: " <>
          card["status"] <>
          if(reason, do: " (" <> reason <> ")", else: "") <> model

      _ ->
        previous <>
          "No completed session yet. Pin a project and arm activity. " <>
          "Legacy session reviews qualify after five minutes of observed activity and three minutes of continuous idle."
    end
  end

  def draft(card) do
    result = card["result"] || card["deterministic"]
    if result, do: clip(result["handoff"] <> "\nNext: " <> result["next_step"], 2048), else: ""
  end

  # Bound bytes without splitting UTF-8. Normalize control characters before native display.
  def clip(value, limit) when is_binary(value) do
    value =
      String.replace(
        value,
        ~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\x{202a}-\x{202e}\x{2066}-\x{2069}]/u,
        " "
      )

    value
    |> String.codepoints()
    |> Enum.reduce_while({[], 0}, fn cp, {acc, size} ->
      if size + byte_size(cp) <= limit,
        do: {:cont, {[cp | acc], size + byte_size(cp)}},
        else: {:halt, {acc, size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp card_status(recording?, card, latest, accepted) do
    cond do
      not recording? ->
        "paused"

      card["status"] in ["pending", "running"] or
          (is_map(latest) and latest["status"] == "running") ->
        "pending"

      accepted || card["scope"] || card["checkpoint"] ->
        "ready"

      true ->
        "recording"
    end
  end

  defp metadata_label(metadata) do
    if metadata,
      do:
        " (#{metadata["source"]}, #{metadata["freshness"]}, UTC #{DateTime.from_unix!(metadata["observed_at_ms"], :millisecond) |> DateTime.to_iso8601()})",
      else: ""
  end
end
