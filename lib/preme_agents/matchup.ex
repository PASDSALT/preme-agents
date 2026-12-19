defmodule PremeAgents.Matchup do
  @moduledoc "Select independent backends for two explicitly supplied decks."
  alias PremeAgents.Decks.Deck

  @spec build(Deck.t(), Deck.t(), keyword()) :: map()
  def build(%Deck{} = deck1, %Deck{} = deck2, opts) do
    b1 = Keyword.get(opts, :seat1_backend, :heuristic)
    b2 = Keyword.get(opts, :seat2_backend, :heuristic)

    mode =
      case {b1, b2} do
        {:heuristic, :heuristic} -> :demo
        {:heuristic, _} -> :mixed
        {_, :heuristic} -> :mixed
        _ -> :live
      end

    %{
      seed: Keyword.get_lazy(opts, :seed, &random_seed/0),
      mode: mode,
      seat1: build_seat("seat1", b1, deck1, opts),
      seat2: build_seat("seat2", b2, deck2, opts)
    }
  end

  defp build_seat(player_id, :jev, deck, opts) do
    %{
      player_id: player_id,
      backend: :jev,
      model: model_override(player_id, opts) || opts[:jev_model] || "jev-latest",
      display_name: "Jev",
      deck: deck
    }
  end

  defp build_seat(player_id, :gemini, deck, opts) do
    %{
      player_id: player_id,
      backend: :gemini,
      model:
        model_override(player_id, opts) || opts[:gemini_model] ||
          "gemini-decision-2",
      display_name: "Gemini Decision",
      deck: deck
    }
  end

  defp build_seat(player_id, :local, deck, opts) do
    %{
      player_id: player_id,
      backend: :local,
      model: model_override(player_id, opts) || "local-ml",
      display_name: name_override(player_id, opts) || "Local ML",
      deck: deck
    }
  end

  defp build_seat(player_id, :heuristic, deck, _opts) do
    label = if player_id == "seat1", do: "Heuristic A", else: "Heuristic B"

    %{
      player_id: player_id,
      backend: :heuristic,
      model: "heuristic",
      display_name: label,
      deck: deck
    }
  end

  defp model_override("seat1", opts), do: opts[:seat1_model]
  defp model_override("seat2", opts), do: opts[:seat2_model]

  defp name_override("seat1", opts), do: opts[:seat1_name]
  defp name_override("seat2", opts), do: opts[:seat2_name]

  defp random_seed do
    <<seed::unsigned-integer-size(63), _::1>> = :crypto.strong_rand_bytes(8)
    seed
  end
end
