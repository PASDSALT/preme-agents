defmodule Mix.Tasks.Preme.Play do
  @shortdoc "Run headless two-player games and optionally save TV recordings"
  @moduledoc """
      mix preme.play --seed 42 --games 3
      mix preme.play --deck1 a.yaml --deck2 b.txt --preme ../preme --record tmp/game.json.gz
      mix preme.play --p1 jev --p2 gemini --seed 42

  Defaults to two local heuristic players and synthetic decks. Specify both
  deck files and a prepared PREME root (--preme or PREME_ROOT) for real games.
  Hosted players require JEV_KEY (or TYPESAFE_API_KEY) or GEMINI_API_KEY.
  Options include --max-steps, --max-turns, --no-smart-pass, --p1-model and
  --p2-model. Multi-game recordings have numbered suffixes and consecutive seeds.
  """
  use Mix.Task
  alias PremeAgents.{Demo, Replay}

  @switches [
    p1: :string,
    p2: :string,
    p1_model: :string,
    p2_model: :string,
    games: :integer,
    seed: :integer,
    max_turns: :integer,
    max_steps: :integer,
    deck1: :string,
    deck2: :string,
    preme: :string,
    record: :string,
    smart_pass: :boolean
  ]

  @impl true
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: @switches)
    if rest != [], do: Mix.raise("Unexpected arguments. See mix help preme.play")

    for key <- [:games, :max_turns, :max_steps], Keyword.get(opts, key, 1) < 1 do
      Mix.raise("--#{key} must be positive")
    end

    seed = Keyword.get(opts, :seed, 1)
    if seed < 0, do: Mix.raise("--seed must be nonnegative")
    games = opts[:games] || 1

    players = [
      seat1_backend: backend(opts[:p1]),
      seat2_backend: backend(opts[:p2]),
      seat1_model: opts[:p1_model],
      seat2_model: opts[:p2_model],
      smart_pass?: Keyword.get(opts, :smart_pass, true)
    ]

    jobs =
      for i <- 1..games do
        path = output_path(opts[:record], i, games)
        if path && File.exists?(path), do: Mix.raise("Refusing to overwrite #{path}")
        {i, seed + i - 1, path}
      end

    Mix.Task.run("app.start")
    {a, b, setup} = decks(opts)
    config = players ++ setup ++ Keyword.take(opts, [:max_turns, :max_steps])

    for {index, game_seed, path} <- jobs do
      result = play(a, b, [seed: game_seed] ++ config, path)
      stats = Map.values(result.seat_stats)
      calls = Enum.sum_by(stats, & &1.api_calls)
      errors = Enum.sum_by(stats, & &1.api_errors)
      fallbacks = Enum.sum_by(stats, & &1.fallbacks)

      Mix.shell().info(
        "Game #{index} seed=#{game_seed} winner=#{result.winner_player_id || "draw"} turns=#{result.turn_count} decisions=#{result.decision_count} calls=#{calls} errors=#{errors} fallbacks=#{fallbacks} end=#{result.ended_reason}"
      )
    end
  end

  defp backend(nil), do: :heuristic
  defp backend("heuristic"), do: :heuristic
  defp backend("jev"), do: require_key(:jev, ["JEV_KEY", "TYPESAFE_API_KEY"])
  defp backend("gemini"), do: require_key(:gemini, ["GEMINI_API_KEY"])
  defp backend(_), do: Mix.raise("Expected heuristic, jev or gemini")

  defp require_key(player, keys) do
    unless PremeAgents.DecisionClient.available?(player),
      do: Mix.raise("Set #{Enum.join(keys, " or ")} to use #{player}")

    player
  end

  defp output_path(nil, _, _), do: nil

  defp output_path(path, i, games) do
    unless String.ends_with?(path, ".json.gz"),
      do: Mix.raise("--record expects a .json.gz filename")

    if games == 1, do: path, else: String.replace_suffix(path, ".json.gz", "-g#{i}.json.gz")
  end

  defp decks(opts) do
    case {opts[:deck1], opts[:deck2], opts[:preme] || System.get_env("PREME_ROOT")} do
      {nil, nil, _} ->
        Demo.setup()

      {a, b, root} when is_binary(a) and is_binary(b) and is_binary(root) ->
        case PremeAgents.load(root, a, b) do
          {:ok, setup} -> setup
          {:error, reason} -> Mix.raise("Failed to load local inputs: #{inspect(reason)}")
        end

      _ ->
        Mix.raise("Provide --deck1 and --deck2 plus --preme or PREME_ROOT")
    end
  end

  defp play(a, b, opts, path) do
    game = if path, do: PremeAgents.record(a, b, opts), else: PremeAgents.play(a, b, opts)

    case game do
      {:ok, replay} when is_binary(path) ->
        {:ok, _} = Replay.save!(replay, path)
        Mix.shell().info("Saved #{path}")
        replay.result

      {:ok, stats} ->
        stats

      {:error, reason} ->
        Mix.raise("Could not start match: #{inspect(reason)}")
    end
  end
end
