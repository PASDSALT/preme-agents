# PREME Agents

Run two-player games on the [PREME rules engine](https://github.com/PASDSALT/preme), compare local and hosted players, and save games for PREME TV. The library runs in a plain Elixir process. It has no Phoenix dependency.

## Play a game

Use Elixir 1.20, Erlang/OTP 29 and Git. From this checkout, run

```sh
mix deps.get --check-locked
mix preme.play --seed 43
mix preme.play --seed 43 --games 3 --record tmp/series.json.gz
```

The default players use local heuristics even when API keys are present. The two synthetic 60-card decks exercise mana, casting and combat without downloading card data. The three-game run saves `series-g1.json.gz` through `series-g3.json.gz` under `tmp/` and increments the seed each game. Existing recordings are protected against accidental overwrites.

Without `--record`, the runner discards playback frames as the game progresses. Each result reports the winning seat, turn and decision counts, provider calls, errors, fallbacks and termination reason. Inspect the termination reason before scoring a draw. Turn and step limits can also end a game.

## Use your own decks

Prepare [PREME at the pinned revision](https://github.com/PASDSALT/preme/tree/f0b2a0e97ae522dda32ace4934599b2352f21306) separately. Follow its local card import instructions, including the oracle submodule and `scripts/data.sh`. Pass the path to that checkout, which contains `data/` and the expanded `templates/`.

```sh
mix preme.play --preme ../preme --deck1 tmp/first.txt --deck2 tmp/second.yaml \
  --seed 81 --record tmp/game.json.gz
```

You can set `PREME_ROOT` instead of passing `--preme`. A text deck uses one quantity and card name per line. Parsing stops at the sideboard. YAML decks require `name`, `by`, and a `cards` list with `card` and `count` fields. Both decks must validate against the supported card pool. The runner loads the pool once per batch.

## Choose players

Each seat accepts `heuristic`, `jev` or `gemini`. The CLI requires a key for each hosted provider you select.

| Player | Environment variable | Default model |
| --- | --- | --- |
| Jev | `JEV_KEY` or `TYPESAFE_API_KEY` | `jev-latest` |
| Gemini | `GEMINI_API_KEY` | `gemini-decision-2` |

```sh
mix preme.play --p1 jev --p2 gemini --seed 43 --record tmp/decisions.json.gz
mix help preme.play
```

Hosted requests can cost money. Each model receives the acting player's view, recent filtered events, and both open decklists. The spectator view includes both hands and stays separate from the decision input. Set `--p1-model` or `--p2-model` to override a provider model. A fixed seed controls game randomness but cannot guarantee repeatable hosted responses. The client can fall back to a heuristic on errors.

## Use the library

```elixir
{a, b, setup} = PremeAgents.Demo.setup()
{:ok, result} = PremeAgents.play(a, b, [seed: 43] ++ setup)
{:ok, replay} = PremeAgents.record(a, b, [seed: 43] ++ setup)
{:ok, _bytes} = PremeAgents.Replay.save!(replay, "tmp/watch.json.gz")
```

For local cards, replace the first line with `{:ok, {a, b, setup}} = PremeAgents.load(root, path1, path2)`. Pass an `:on_progress` callback to observe decisions. To use PREME's playtest and invariant checks, pass `policy_mod: PremeAgents.Policy` and `policy_ctx: PremeAgents.Policy.new_ctx()` to `Preme.Playtest.Runner.play_game/3`. The [integration tests](test/headless_test.exs) give a complete example.

## Watch and test

Point PREME TV's `PREME_TV_REPLAYS_DIR` at an absolute directory containing trusted recordings. The player uses the existing TV catalog and art for recognized cards. Replays may contain private hands, prompts, provider output and imported card text. Keep generated games and card data local. Only load trusted replay files because decoding restores Elixir terms, including atoms.

```sh
mix format --check-formatted
mix test --warnings-as-errors
```

Tests use synthetic inputs and simulated provider responses. No model keys or card imports are needed.

## License

The [MIT License](LICENSE) covers the original code and tests. Third-party card data, artwork, rules, and hosted services remain subject to their own terms. PREME Agents is an independent project unaffiliated with Wizards of the Coast or Scryfall.
