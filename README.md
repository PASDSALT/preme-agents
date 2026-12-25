# PREME Agents

**PREME Agents** is a headless game runner and decision-model harness for [PREME](https://github.com/PASDSALT/preme) (Pat's Really Excellent Magic Engine). It pits AI decision models and local heuristic bots against each other in full two-player *Magic: The Gathering* games directly on the rules engine—without a web server or UI—and optionally saves every board state, prompt, and option probability into self-contained replay files for [PREME TV](https://preme.dev).

The library runs in a plain Elixir process with no Phoenix dependency, and includes two synthetic 60-card decks so you can play games, record replays, and run the test suite immediately without downloading card data or configuring API keys.

> **Note:** PREME Agents is a headless runner and model client, not a web UI or card database. Playing with real *Magic: The Gathering* cards requires a locally prepared [PREME](https://github.com/PASDSALT/preme) checkout, and hosted AI players require your own provider API keys.

## Why this exists

A rules engine like [PREME](https://github.com/PASDSALT/preme) enforces what moves are legal, and [PREME Oracle](https://github.com/PASDSALT/preme-oracle) checks isolated rules scenarios—but neither plays full games by itself.

Connecting AI models to a real *Magic: The Gathering* engine turns out to be a hard problem of its own:

- **Hidden information.** An acting player may only see its own hand, public zones, and cards it has legally observed—never the opponent's hidden hand—even while a spectator replay shows both hands face-up.
- **Decision shaping.** Naive wrappers struggle on real Magic boards. Holding two copies of the same card splits probability mass across identical options; evaluating each creature independently produces incoherent attack or block plans; and querying a model on every empty phase transition burns dozens of wasted API calls per turn.
- **Inspectable comparisons without a web app.** Comparing models, running multi-game series, or debugging surprising plays requires capturing the exact prompt, legal options, and calibrated probabilities behind every choice—without coupling the game runner to a Phoenix server.

PREME Agents pulls that entire decision layer—player observations, action pruning, coordinated combat and library choices, smart priority passing, provider clients, and lossless replay recording—into one standalone Elixir library shared by CLI runs, PREME's playtest invariant checker, and [PREME TV](https://preme.dev).

## How it works

On each turn, PREME Agents drives `Preme.Engine` through four layers:

- **Player-scoped observations ([`ModelContext`](lib/preme_agents/model_context.ex)).** Builds a rules-legal text view from `Preme.Projection.for_player/2`—public zones, your hand, untapped mana sources, recent plays, open decklists, and a legal notepad of opponent cards previously revealed—keeping the opponent's hidden hand strictly separate from model input.
- **Decision shaping ([`ActionDedup`](lib/preme_agents/action_dedup.ex), [`CoordinatedDecision`](lib/preme_agents/coordinated_decision.ex), [`SmartPass`](lib/preme_agents/smart_pass.ex)).** Deduplicates functionally identical legal actions so probability mass isn't split across duplicate copies; groups multi-part choices (attackers, blockers, scry/surveil, and top-of-library ordering) into coordinated plans; and optionally auto-passes quiet empty-stack steps so models are only called when a real decision exists.
- **Pluggable players ([`DecisionClient`](lib/preme_agents/decision_client.ex)).** Each seat independently chooses a local `:heuristic` bot, a custom `:local` scorer callback (with hidden-information-safe determinization for Elixir ML or search bots), TypeSafe **Jev** (`:jev`), or Google **Gemini Decisions** (`:gemini`). Every decision returns a structured trace recording the exact prompt, candidate options, and probabilities or scores, with automatic fallback to the heuristic bot on provider errors.
- **Lossless replays ([`Recorder`](lib/preme_agents/recorder.ex), [`BroadcastProjection`](lib/preme_agents/broadcast_projection.ex), [`Replay`](lib/preme_agents/replay.ex)).** When recording is enabled, every beat—open-hands spectator state, intermediate frames, event logs, and decision traces—is written to a gzipped JSON file (`.json.gz`) that can be inspected with `zcat ... | jq .` or loaded into PREME TV. Without `--record`, playback frames are discarded as the game progresses.

## Try it

Requires Elixir 1.20, Erlang/OTP 29, and Git.

### Play a quick game (no API keys or card downloads needed)

From the repository root, install locked dependencies and run a game or a three-game series:

```sh
mix deps.get --check-locked
mix preme.play --seed 43
mix preme.play --seed 43 --games 3 --record tmp/series.json.gz
```

Example output:

```text
Game 1 seed=43 winner=seat1 turns=14 decisions=42 calls=0 errors=0 fallbacks=0 end=normal
```

The default seats use the local heuristic player even when API keys are set in your environment. The two built-in synthetic 60-card decks exercise mana, casting, and combat without downloading any card data. Multi-game runs increment the seed each game and write `series-g1.json.gz` through `series-g3.json.gz` under `tmp/`, refusing to overwrite existing files.

Each summary line reports the winning seat, turn and decision counts, provider API calls, errors, heuristic fallbacks, and termination reason (`end=`). Inspect the termination reason before scoring a draw—turn and step limits (`--max-turns`, `--max-steps`) can also end a game.

### Play with hosted decision models

Each seat (`--p1` and `--p2`) accepts `heuristic`, `jev`, or `gemini`. Selecting a hosted provider requires its API key:

| Player | Environment variable | Default model |
| --- | --- | --- |
| Heuristic (`heuristic`) | *(none)* | Local built-in bot |
| TypeSafe Jev (`jev`) | `JEV_KEY` or `TYPESAFE_API_KEY` | `jev-latest` |
| Google Gemini Decisions (`gemini`) | `GEMINI_API_KEY` | `gemini-decision-2` |

```sh
mix preme.play --p1 jev --p2 gemini --seed 43 --record tmp/decisions.json.gz
mix help preme.play
```

Hosted requests can cost money. Each model receives only the acting player's legal view, recent filtered events, and both open decklists—the open-hands spectator view stays separate from model inputs. Use `--p1-model` or `--p2-model` to override a provider's default model, and `--no-smart-pass` to disable priority auto-passing. A fixed `--seed` controls game randomness (such as shuffling) but cannot guarantee identical responses from hosted models. On API errors, the client can fall back to the local heuristic so a match finishes cleanly.

### Play with real cards and your own decks

To run `preme-agents` against PREME P13 (`f2a5459` or later) and real *Magic: The Gathering* cards, prepare a local PREME checkout at commit `f2a5459` or later. The GitHub `ref:` pin in `mix.exs` / `mix.lock` remains at the fetchable public commit (`2a308c8`) until PREME P13 (`f2a5459`, ahead of published tip `399621a`) is published on GitHub; point `PREME_PATH` at your local P13 checkout when compiling, testing, and running (`PremeAgents.PremeCompat.check!/0` runs at application startup and fails immediately if given an older PREME lacking P9/P12/P13 APIs including `Projection.mana_summary/2`, `LegalActions.reachability/3`, `LegalActions.choice_bounds/3`, `PaymentPlanner.feasibility/3`, projected `{:optional_amount, _}` descriptors, or replayable `{:auto_pay_optional_x, x, policy}` execution). Follow PREME's local card import instructions (`scripts/import_patterns.exs` / `scripts/data.sh`), then pass the path to that checkout—which holds `data/` and the expanded `templates/`—via `--preme` or `PREME_ROOT` (and `PREME_PATH` for Mix):

```sh
PREME_PATH=../preme mix preme.play --preme ../preme --deck1 tmp/first.txt --deck2 tmp/second.yaml \
  --seed 81 --record tmp/game.json.gz
```

Two deck formats are supported:

- **Plain text (`.txt`):** one `<count> <card name>` entry per line; parsing stops at the sideboard.
- **YAML (`.yaml`):** requires `name`, `by`, and a `cards` list of `{card, count}` entries.

Both decks are validated against PREME's supported card pool, which is loaded once per batch.

### Use as an Elixir library

```elixir
{a, b, setup} = PremeAgents.Demo.setup()
{:ok, result} = PremeAgents.play(a, b, [seed: 43] ++ setup)
{:ok, replay} = PremeAgents.record(a, b, [seed: 43] ++ setup)
{:ok, _bytes} = PremeAgents.Replay.save!(replay, "tmp/watch.json.gz")
```

- For local cards, replace the first line with `{:ok, {a, b, setup}} = PremeAgents.load(root, path1, path2)`.
- Pass an `:on_progress` callback to observe decisions as they happen.
- To run these players inside PREME's own playtest and invariant checker, pass `policy_mod: PremeAgents.Policy` and `policy_ctx: PremeAgents.Policy.new_ctx()` to `Preme.Playtest.Runner.play_game/3` (do not log `policy_ctx` directly, as it can hold API credentials). See [test/headless_test.exs](test/headless_test.exs) for a complete example.

### Watch recordings and run tests

To watch saved `.json.gz` games in PREME TV, point `PREME_TV_REPLAYS_DIR` at an absolute directory containing trusted recordings; the viewer uses its existing catalog and art for recognized cards. Replays can contain private hands, prompts, provider output, and imported card text, so keep generated games and card data local. **Only load trusted replay files**, because decoding restores Elixir terms including atoms.

Run formatting and the test suite (41 tests across 4 files):

```sh
mix format --check-formatted
mix test --warnings-as-errors
```

The default tests use synthetic decks and simulated provider responses, requiring no API keys or card downloads.

To check 20 real-card games with a seeded local random scorer, point the recording test at a prepared PREME checkout and two supported deck files.

```sh
D1_CARD_ROOT=../preme D1_DECK_A=tmp/first.yaml D1_DECK_B=tmp/second.yaml \
  mix test --warnings-as-errors test/recording_truth_test.exs
```

The test saves and reloads each recording, replays successful actions through PREME, and compares combat declarations, damage and life changes in order. It also checks each decision against the engine attempts unless the recording marks a substitution.

For live blocker decisions, pass the answering seat's `Preme.Projection.describe_prompt/2` result to `DecisionClient.answer_prompt/4`. The recorder does this automatically. The pinned engine's standalone `Playtest.Runner` callback supplies only a basic prompt, so the client records a heuristic fallback for blockers when the combat offer is absent.

### Interactive players

Use `PremeAgents.Decision.scorer/1` when a player selects a numbered answer.
The same client that prepares hosted decisions maps the selection back to
engine terms and records the decision trace. For example, a terminal player
can supply this context to `PremeAgents.Policy` in the playtest runner.

```elixir
scorer = PremeAgents.Decision.scorer(fn menu ->
  IO.puts(menu.observation)
  IO.puts(menu.question)
  for {label, i} <- Enum.with_index(menu.labels, 1), do: IO.puts("#{i}. #{label}")
  IO.gets("> ") |> String.trim() |> String.to_integer()
end)

ctx = PremeAgents.Policy.new_ctx(backend: :local, local_scorer: scorer)
```

The selector sees one question at a time. A multi-card score request may ask
several questions before the engine advances. Return a one-based index, even
for yes/no and score questions. Invalid responses enter the client's existing
scorer error and fallback path. Keep the full client context private.

## Where to start

- [CLI task (`mix preme.play`)](lib/mix/tasks/preme.play.ex) — argument parsing, batch seeding, and summary output.
- [PremeAgents](lib/preme_agents.ex) and [Recorder](lib/preme_agents/recorder.ex) — top-level API (`load/3`, `play/3`, `record/3`) and game loop.
- [DecisionClient](lib/preme_agents/decision_client.ex) and [Policy](lib/preme_agents/policy.ex) — Jev, Gemini, and heuristic players plus the `Preme.Playtest.Policy` adapter.
- [ModelContext](lib/preme_agents/model_context.ex), [ActionDedup](lib/preme_agents/action_dedup.ex), [CoordinatedDecision](lib/preme_agents/coordinated_decision.ex), [PaymentBounds](lib/preme_agents/payment_bounds.ex), and [SmartPass](lib/preme_agents/smart_pass.ex) — observation formatting, action deduplication, joint choices, engine-verified payment bounds, and priority auto-passing.
- [Replay](lib/preme_agents/replay.ex), [Codec](lib/preme_agents/replay/codec.ex), and [BroadcastProjection](lib/preme_agents/broadcast_projection.ex) — open-hands broadcast views and `.json.gz` replay persistence.
- [Decks](lib/preme_agents/decks.ex) and [Demo](lib/preme_agents/demo.ex) — local deck parsing/validation and built-in synthetic 60-card decks.
- [Decision Model Behavior & Evaluation Findings](docs/DECISION_MODEL_FINDINGS.md) — empirical findings from 3,399+ games on positional bias, binary yes/no framing bias, entropy & vote-splitting, option-attached facts vs. global coaching, and harness benchmarks.

## Unofficial notice, license, and dependencies

PREME Agents is an unofficial, independent project. Wizards of the Coast and Scryfall do not sponsor or endorse it. *Magic: The Gathering* and associated materials belong to their respective owners.

The [MIT License](LICENSE) covers the original code, tests, and documentation in this repository. It grants no rights to third-party card data, artwork, rules, or hosted model services, which remain subject to their own terms.

Mix fetches [preme](https://github.com/PASDSALT/preme) (MIT, pinned at fetchable GitHub commit `2a308c8`; requires local `PREME_PATH` at P13 `f2a5459` or later until P13 is published), [yaml_elixir](https://hex.pm/packages/yaml_elixir) (MIT), and its transitive dependency [yamerl](https://hex.pm/packages/yamerl) (BSD 2-Clause) separately. Each dependency carries its own license.

### Training from recorded choices

For single-choice decisions, join `decision.choice_probabilities` to the
original question's criteria by option key. The display list can be sorted,
shortened or contain duplicate labels. The separate `chosen_key` records
the final choice after any decision rules. The `summoning_sick_ids` field
preserves the public annotations used by the player at decision time.
Older replays may lack these optional fields.

### Trusted Runner integration

With a PREME version supporting seat preparation, install the host hook
explicitly for each participating seat. For local development set PREME_PATH
to the corresponding engine checkout.

```elixir
ctx = PremeAgents.Policy.new_ctx(backend: :heuristic, optional_x_sources: :auto)
Preme.Playtest.Runner.play_game(%{store: store}, decks,
  policies: %{a: {PremeAgents.Policy, ctx}, b: {Preme.Playtest.Policy.Heuristic, %{}}},
  prepare_prompt: %{a: &PremeAgents.Policy.prepare_prompt/4})
```

The trusted function receives live state and only its own seat context.
Keep both away from selectors and logging. The hook adds payment facts to
the projected offer. Runner skips selection for proven answers and enabled
strategic shortcuts. Set optional_x_sources per seat to :auto (default),
:lands_only or explicitly :all_sources. Set manland_exclude_oid in that
context for optional payments. Without the hook the policy uses estimates.
