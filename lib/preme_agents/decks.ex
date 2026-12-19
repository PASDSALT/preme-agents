defmodule PremeAgents.Decks do
  @moduledoc """
  Load and validate local YAML and text decklists against a PREME pool.
  """

  alias Preme.Deck, as: EngineDeck
  alias Preme.Deck.Pool
  alias PremeAgents.Decks.Deck

  @spec all_card_names([Deck.t()]) :: [String.t()]
  def all_card_names(decks) when is_list(decks) do
    decks
    |> Enum.flat_map(fn %Deck{cards: cards} -> Enum.map(cards, & &1.card) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec expand_for_engine(Deck.t(), Pool.t()) :: [Preme.CardDefinition.t()]
  def expand_for_engine(%Deck{cards: cards}, %Pool{} = pool) do
    pairs = Enum.map(cards, fn %{card: name, count: count} -> {name, count} end)
    {:ok, expanded} = EngineDeck.expand(pairs, pool)
    expanded
  end

  @doc """
  Loads all preset and classic YAML decks from `dir` without validating against
  `Preme.Deck.Pool` (used by standalone replay-only boots and catalog export).
  """
  @spec load_unvalidated(Path.t()) :: {:ok, [Deck.t()]} | {:error, String.t()}
  def load_unvalidated(dir) when is_binary(dir) do
    case load_from_dir(dir) do
      {:ok, decks} -> {:ok, decks}
      {:error, reason} -> {:error, "Failed to load decks from #{dir}: #{inspect(reason)}"}
    end
  end

  @spec load_and_validate(Path.t(), Pool.t()) :: {:ok, [Deck.t()]} | {:error, String.t()}
  def load_and_validate(dir, %Pool{} = pool) do
    with {:ok, decks} <- load_from_dir(dir),
         :ok <- validate_all(decks, pool) do
      {:ok, decks}
    else
      {:error, failures} when is_list(failures) ->
        {:error, format_validation_errors(failures)}

      {:error, reason} ->
        {:error, "Failed to load decks from #{dir}: #{inspect(reason)}"}
    end
  end

  @doc """
  Loads a single deck from either a YAML file (`.yaml`/`.yml`) or an MTGO /
  Arena plain-text decklist (`4 Lightning Bolt`, stopping at `Sideboard`).
  """
  @spec load_file(Path.t()) :: {:ok, Deck.t()} | {:error, term()}
  def load_file(path) when is_binary(path) do
    case String.downcase(Path.extname(path)) do
      ext when ext in [".yaml", ".yml"] ->
        with {:ok, raw} <- YamlElixir.read_from_file(path) do
          parse_deck(raw, path)
        end

      _ ->
        with {:ok, content} <- File.read(path) do
          parse_mtgo_text(content, path)
        end
    end
  end

  def resolve_file(path, pool) do
    if File.exists?(path) do
      with {:ok, deck} <- load_file(path),
           :ok <- EngineDeck.validate(deck.cards, pool) do
        {:ok, deck}
      end
    else
      {:error, {:unknown_deck, path}}
    end
  end

  defp load_from_dir(dir) do
    top_paths = dir |> Path.join("*.yaml") |> Path.wildcard() |> Enum.sort()
    classic_paths = dir |> Path.join("classics/*.yaml") |> Path.wildcard() |> Enum.sort()
    paths = top_paths ++ classic_paths

    if paths == [] do
      {:error, {:no_decks_found, dir}}
    else
      load_deck_files(paths, [])
    end
  end

  defp load_deck_files([], acc), do: {:ok, Enum.reverse(acc)}

  defp load_deck_files([path | rest], acc) do
    with {:ok, raw} <- YamlElixir.read_from_file(path),
         {:ok, deck} <- parse_deck(raw, path) do
      load_deck_files(rest, [deck | acc])
    else
      {:error, reason} -> {:error, {:invalid_deck_file, path, reason}}
    end
  end

  defp validate_all(decks, %Pool{} = pool) do
    failures =
      Enum.flat_map(decks, fn %Deck{name: name, cards: cards} ->
        case EngineDeck.validate(cards, pool) do
          :ok -> []
          {:error, violations} -> [{name, violations}]
        end
      end)

    if failures == [], do: :ok, else: {:error, failures}
  end

  defp format_validation_errors(failures) do
    details =
      Enum.map_join(failures, "\n", fn {deck_name, violations} ->
        "  - #{deck_name}: #{inspect(violations)}"
      end)

    "Deck validation failed:\n#{details}"
  end

  defp parse_deck(%{"name" => name, "by" => by, "cards" => raw_cards} = raw, path)
       when is_binary(name) and name != "" and is_binary(by) and by != "" and is_list(raw_cards) do
    case parse_cards(raw_cards, []) do
      {:ok, cards} ->
        total = Enum.reduce(cards, 0, fn %{count: count}, sum -> sum + count end)
        category = parse_category(Map.get(raw, "category"), path)

        {:ok,
         %Deck{
           id: Path.basename(path, Path.extname(path)),
           name: name,
           by: by,
           credit: "by #{by}",
           source: Map.get(raw, "source"),
           cards: cards,
           total_cards: total,
           category: category,
           era: Map.get(raw, "era"),
           event: Map.get(raw, "event"),
           adaptations: parse_adaptations(Map.get(raw, "adaptations"))
         }}

      {:error, _} = err ->
        err
    end
  end

  defp parse_deck(_, _path), do: {:error, :missing_required_fields}

  defp parse_category("classic", _path), do: :classic
  defp parse_category("custom", _path), do: :custom
  defp parse_category("preset", _path), do: :preset

  defp parse_category(_, path) do
    if String.contains?(path, "/classics/"), do: :classic, else: :preset
  end

  defp parse_adaptations(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp parse_adaptations(_), do: []

  defp parse_cards([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_cards([%{"card" => card, "count" => count} | rest], acc)
       when is_binary(card) and card != "" and is_integer(count) and count >= 1 do
    parse_cards(rest, [%{card: card, count: count} | acc])
  end

  defp parse_cards([bad | _rest], _acc), do: {:error, {:invalid_card_entry, bad}}

  defp ignored_mtgo_line?(line) do
    line == "" or String.starts_with?(line, "//") or String.starts_with?(line, "#") or
      String.match?(line, ~r/^(deck|mainboard|main)\b/i)
  end

  defp parse_mtgo_text(content, path) do
    lines =
      content
      |> String.split(~r/\r?\n/)
      |> Enum.map(&String.trim/1)
      |> Enum.take_while(&(not String.match?(&1, ~r/^sideboard\b/i)))
      |> Enum.reject(&ignored_mtgo_line?/1)

    cards =
      lines
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/^(\d+)x?\s+(.+?)(?:\s+\([A-Z0-9]+\)\s+\S+)?$/, line) do
          [_, count_str, card_name] ->
            [%{card: String.trim(card_name), count: String.to_integer(count_str)}]

          _ ->
            []
        end
      end)

    if cards == [] do
      {:error, {:empty_deck_file, path}}
    else
      total = Enum.reduce(cards, 0, &(&1.count + &2))
      id = Path.basename(path, Path.extname(path))

      {:ok,
       %Deck{
         id: id,
         name: id |> String.replace(["-", "_"], " ") |> String.trim(),
         by: "Custom",
         credit: "Custom list",
         source: Path.basename(path),
         cards: cards,
         total_cards: total,
         category: :custom
       }}
    end
  end
end
