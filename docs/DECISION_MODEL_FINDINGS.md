# Decision Model Behavior & Harness Evaluation Findings

*Empirical findings from 3,399+ full two-player Magic: The Gathering games played through `PremeAgents` on `Preme.Engine` across 19 decks and 14 matchups (7 Classic tournament matchups, 5 unseen Foundations decks, and 3 Cross-Era matchups), evaluating TypeSafe **Jev** (`jev-latest`), Google **Gemini Decision** (`gemini-decision-2`), and PREME's deterministic `Heuristic` bot.*

---

## 1. Executive Summary

Unlike chat LLMs with a chain-of-thought scratchpad, **single-pass decision models** (`jev-latest`, `gemini-decision-2`) map an observation and a list of candidate options directly into calibrated probabilities or yes/no propensities in a single forward pass. Connecting them to a full rules engine revealed that **how choices are framed, ordered, pruned, and annotated matters as much as the underlying model**.

Across **18 engineering iterations (`v0 → v18`)** and **3,399+ recorded games** (with **0 heuristic fallbacks** across all `v4–v18` benchmarks):

1. **Both hosted decision models exhibit measurable, opposite positional biases** in randomized option-order trials — monotonic **primacy bias** in `gemini-decision-2` (`−2.8` to `−3.4 pp` from first to last slot) versus **non-linear recency-then-primacy bias** in `jev-latest` (`+4.8` to `+7.9 pp` favoring the last slot on 2–3 options, `p = 8.36 × 10⁻⁴`; peaking at slot 3 on 4 options; flipping to `−8.2 pp` primacy on 5 options, `p = 0.018`).
2. **Binary yes/no endpoints (`ask_noul`) carry severe task-specific prior skew that resists prose hints.** Under `ask_noul`, `jev-latest` bottomed **95.7%** of Scry 1 cards (`44/46`) and paid **97.1%** of optional shockland life payments (`33/34`, declining **0/5** even when explicitly advised to decline). Reframing those exact decisions as explicit **2-option `ask_choice`** prompts immediately restored calibrated Scry (`77.3%` Top) and **100% (`36/36`)** curve-aware shockland compliance.
3. **Distribution entropy differs sharply across models and drives plurality vote-splitting.** `gemini-decision-2` produces sharper distributions (`mean top-option prob = 0.758`, normalized entropy `0.541`) and passes far more patiently (`67.5%` on 2-option priority), whereas `jev-latest` is flatter (`mean top-option prob = 0.653`, normalized entropy `0.719`) and more action-biased (`41.0%` pass rate). Because flat distributions split probability mass across multiple good actions, `Pass priority` won argmax despite `p(Pass) < 0.50` nearly **2× as often** for Jev (`4.69%`) as for Gemini (`2.56%`).
4. **Static deck/matchup coaching *hurts* single-pass decision models (`p = 0.0117`), while local option-attached facts yield massive gains (`p = 3.02 × 10⁻⁹`).** Both verbose matchup guides and 8-word role tags degraded play (`47–65`, `1–10` decisive mirror sweeps). Conversely, computing exact tactical consequences locally and attaching them directly to option labels drove **+16–17 percentage points** against the fixed deterministic `Heuristic` anchor (`47.7% → 63.3%–65.1%`, `36–6` sweeps, `p = 2.83 × 10⁻⁶`) and **`64–13` decisive sweeps** against frozen `v4_baseline` (`315–213`, `p = 3.02 × 10⁻⁹`) — with **zero extra API calls** and **zero deck-specific rules**.
5. **Many apparent "AI blunders" were actually projection or action-space fidelity bugs.** Missing public summoning sickness, hidden CR 708.5 morph face-up identity, truncated planeswalker abilities, color-blind cast checks, and self-tapping manlands repeatedly produced decisions that looked irrational until audited from raw replay traces.

---

## 2. General Decision Model Behavior

The findings below are model- and interface-level phenomena observed across thousands of live decisions, independent of any specific Magic deck.

### 2.1 Option-Order (Positional) Bias — Opposite Directions & Non-Linearity

Because [`DecisionClient`](../lib/preme_agents/decision_client.ex) shuffles candidate items via `shuffle(items, ctx.rng)` before assigning option keys (`o000`, `o001`, …), every priority and combat prompt after Decision #1 (`play_draw`) is a **natural randomized controlled trial (RCT)** of positional bias. Measuring how often the exact same semantic anchor (`"Pass priority"` or `"Do not attack"`) is chosen—and what mean probability it receives—as a function of its randomly assigned slot isolates pure positional bias with zero label-matching ambiguity.

#### Randomized Positional Bias RCT (`v4_series`: 140 games, Jev vs. Gemini; `s2_v18`: 140 games, Jev)

| Model (Dataset) | Decision Kind | Options (`n`) | `N` | Choose % by Slot (`o0 → o{n-1}`) | Mean Prob % by Slot (`o0 → o{n-1}`) | Last − First (Rate / Prob) | Two-Sided `p` (Rate) |
| :--- | :--- | :---: | :---: | :--- | :--- | :---: | :---: |
| **`gemini-decision-2`** (`v4`) | `priority` (`Pass`) | 2 | 1,706 | `69.2%` → `66.0%` | `64.8%` → `61.7%` | `−3.1 pp` / `−3.1 pp` | `0.166` |
| **`gemini-decision-2`** (`v4`) | `priority` (`Pass`) | 3 | 1,112 | `45.4%` → `44.8%` → `43.3%` | `42.5%` → `40.4%` → `39.7%` | `−2.1 pp` / `−2.8 pp` | `0.570` |
| **`gemini-decision-2`** (`v4`) | `priority` (`Pass`) | 4 | 820 | `36.1%` → `33.7%` → `32.9%` → `31.9%` | `30.9%` → `29.2%` → `28.1%` → `27.5%` | `−4.2 pp` / `−3.4 pp` | `0.372` |
| **`gemini-decision-2`** (`v4`) | `attackers` (`Hold`) | 2 | 302 | `19.1%` → `11.4%` | `22.2%` → `19.9%` | `−7.7 pp` / `−2.3 pp` | `0.063` |
| **`jev-latest`** (`v4`) | `priority` (`Pass`) | 2 | 1,248 | `38.1%` → `43.9%` | `38.1%` → `43.2%` | **`+5.8 pp` / `+5.1 pp`** | **`0.037`** |
| **`jev-latest`** (`v4`) | `priority` (`Pass`) | 3 | 765 | `11.3%` → `17.7%` → `18.9%` | `16.6%` → `22.2%` → `20.9%` | **`+7.6 pp` / `+4.4 pp`** | **`0.019`** |
| **`jev-latest`** (`v4`) | `priority` (`Pass`) | 4 | 523 | `9.3%` → `6.5%` → `14.3%` → `6.8%` | `11.7%` → `10.6%` → `15.6%` → `10.8%` | `−2.6 pp` / `−0.9 pp` | `0.462` |
| **`jev-latest`** (`v4`) | `priority` (`Pass`) | 5 | 303 | `9.3%` → `7.2%` → `8.9%` → `2.9%` → `1.5%` | `8.1%` → `8.6%` → `12.1%` → `8.0%` → `6.7%` | **`−7.8 pp` / `−1.5 pp`** | `0.050` |
| **`jev-latest`** (`s2_v18`) | `priority` (`Pass`) | 2 | 2,620 | `40.2%` → `45.0%` | `40.0%` → `44.4%` | **`+4.8 pp` / `+4.5 pp`** | **`0.013`** |
| **`jev-latest`** (`s2_v18`) | `priority` (`Pass`) | 3 | 1,640 | `14.5%` → `20.5%` → `22.4%` | `17.8%` → `23.1%` → `24.1%` | **`+7.9 pp` / `+6.3 pp`** | **`8.36 × 10⁻⁴`** |
| **`jev-latest`** (`s2_v18`) | `priority` (`Pass`) | 4 | 1,210 | `7.7%` → `12.1%` → `13.1%` → `11.0%` | `11.9%` → `12.8%` → `16.7%` → `13.8%` | `+3.2 pp` / `+1.9 pp` | `0.191` |
| **`jev-latest`** (`s2_v18`) | `priority` (`Pass`) | 5 | 599 | `11.5%` → `4.1%` → `5.8%` → `4.8%` → `3.3%` | `10.7%` → `8.1%` → `9.4%` → `9.0%` → `6.6%` | **`−8.2 pp` / `−4.1 pp`** | **`0.018`** |

**Key patterns:**
- **`gemini-decision-2` shows consistent, monotonic primacy bias:** Across `n = 2`, `3`, `4` priority prompts and `n = 2` attacker prompts, both selection frequency and mean assigned probability decline strictly monotonically from `o0` to `o{n-1}` (`−2.3` to `−3.4 pp` mean probability).
- **`jev-latest` shows a striking, replicated non-linear positional curve:** Across two independent 140-game corpora, `jev-latest` exhibits strong **recency bias** on `n = 2` (`+4.8` to `+5.8 pp`) and `n = 3` (`+7.6` to `+7.9 pp`, `p = 8.36 × 10⁻⁴`), shifts to a **middle-late peak at `o2`** on `n = 4` (`15.6%–16.7%` mean prob vs. `10.6%–13.8%` in other slots), and **flips to primacy (`o0 > o4`) on `n = 5`** (`−7.8` to `−8.2 pp`, `p = 0.018`).
- **Practical takeaway:** Deterministic option ordering (e.g., always listing `Pass priority` first or last) will systematically distort both models in opposite directions. **Randomizing option order per call is mandatory.** (Note also that seeding `ctx.rng` per game rather than using a fixed initial RNG avoids deterministic slot assignment on Decision #1.)

---

### 2.2 Binary Yes/No (`ask_noul`) Prior Skew vs. Explicit 2-Option `ask_choice`

The single highest-leverage behavioral discovery of the project was how differently decision models treat **scalar yes/no (`ask_noul`)** versus **explicit 2-way `ask_choice`**.

#### Observed Binary Yes/No (`ask_noul`) Distributions in `v4_series` (140 Games)

| Decision Kind | `gemini-decision-2` (`ask_noul`) | `jev-latest` (`ask_noul`) | Behavioral Failure Observed |
| :--- | :--- | :--- | :--- |
| **`scry` (Scry 1)** | `13 Top (32.5%)` / `27 Bottom (67.5%)` | **`2 Top (4.3%)` / `44 Bottom (95.7%)`** | Both models—especially Jev—blindly bottomed needed lands and removal |
| **`pay_optional_cost`** (Shocklands / Taxes) | `24 Pay 2 life` / `13 Decline` (`64.9%` pay) | **`33 Pay 2 life` / `1 Decline` (`97.1%` pay)** | Jev paid 2 life on turn 1 with zero 1-drops; even explicit `"RECOMMENDED: decline"` prose inside `ask_noul` yielded **`0/5` declines** in `v16` |
| **`mulligan`** (7-card hand) | `85 Keep` / `55 Mulligan` (`39.3%` mull; `0.49/g`) | `118 Keep` / `22 Mulligan` (`15.7%` mull; `0.19/g`) | Strong Keep/YES inertia in Jev (Gemini mulliganed **2.65×** as often) |
| **`choose_buyback`** | `4 Pay (15.4%)` / `22 Normal` | `23 Pay (50.0%)` / `23 Normal` | Jev clicked YES on unaffordable `Forbid` buyback, causing cancelled casts until affordability-gated |
| **`confirm_may`** | `116 Yes` / `0 No` (`100%`) | `71 Yes` / `1 No` (`98.6%`) | Purely beneficial `may` triggers (`Nettle Sentinel`, `Renewed Faith`) waste API calls (~51% of Elves combo turns) |

#### Impact of Replacing `ask_noul` with Explicit 2-Option `ask_choice` (Live `jev-latest` Replays)

| Decision | Under Binary `ask_noul` | Under Explicit 2-Way `ask_choice` (`v15`/`v18`) |
| :--- | :--- | :--- |
| **`Scry 1`** (`Keep on top` vs. `Put on bottom`) | `2 Top / 44 Bottom` (`4.3%` Top in `v4`; `25.8%` Top pre-`v15`) | **`92 Top / 27 Bottom` (`77.3%` Top in `v18`)** — keeps early lands/removal at 75–82%, bottoms T12 flooded lands at 92% |
| **Shockland `Pay 2 life`** (`Pay 2 life` vs. `Enter tapped`) | `33 Pay / 1 Decline` (`v4`); **`0 / 5` advised declines (`0%`)** in `v16` | **`14 / 14` (100%) advised declines** + **`22 / 22` (100%) advised pays** = **`36 / 36` (100%)** curve-aware compliance in `v18` |

**Why this happens:** Scalar yes/no heads carry strong, asymmetric default priors tied to phrasing (e.g., `"Pay ...?"` triggers a YES prior, `"Keep on top?"` triggers a NO prior), and those priors overwhelm advisory text buried inside the observation block. Converting a non-trivial binary decision into an explicit 2-way `ask_choice` forces the model to **directly compare two concrete option descriptions** side by side, neutralizing the yes/no prior and restoring near-100% tactical sensitivity.

---

### 2.3 Distribution Sharpness (Entropy), Action Bias & Plurality Vote-Splitting

Comparing choice probability distributions across all `v4_series` probability-metric decisions reveals two distinct model "personalities":

| Behavioral Metric (`v4_series`, 140 Games) | `gemini-decision-2` | `jev-latest` |
| :--- | :---: | :---: |
| **Choice Decisions Analyzed (`N`)** | 5,611 | 4,187 |
| **Mean Chosen-Option Probability (`mean_top_p`)** | **`0.758`** | `0.653` |
| **Mean Normalized Entropy (`H / ln(n)`)** | **`0.541`** (sharper) | `0.719` (flatter) |
| **High-Confidence Choices (`p >= 0.90` / `>= 0.95`)** | `30.9%` / `16.6%` | `13.1%` / `8.4%` |
| **Sub-Majority Argmax Choices (`p < 0.50`)** | `10.8%` | **`21.8%`** (2.0×) |
| **2-Option Priority Pass Rate (`n = 2`)** | **`67.5%`** (patient) | `41.0%` (proactive) |
| **Priority `Pass` Plurality Vote-Split (`n >= 3`, `p_pass < 0.50` yet Pass wins)** | `68 / 2,652` (`2.56%`) | **`81 / 1,726` (`4.69%`)** (1.83×) |

Two operational consequences follow directly:
1. **Plurality Vote-Splitting:** When a player holds three good proactive plays (e.g., `Forbid 0.27`, `Counterspell 0.22`, `Force Spike 0.10`), the model's total probability mass on *"act now"* is `0.59`, yet `Pass priority (0.41)` wins argmax because the proactive options split each other's mass. Because `jev-latest` has higher entropy (`0.719` vs. `0.541`), it suffered vote-splitting nearly **twice as often** (`4.69%` vs. `2.56%`). Grouping identical copies ([`ActionDedup`](../lib/preme_agents/action_dedup.ex)), pruning dominated options, and applying an anti-vote-splitting check (`anti_vote_split?: true`, acting when total proactive mass `1 - p_pass` exceeds a conservative threshold and the top proactive option is non-cautioned) directly eliminates this artifact.
2. **Action Bias vs. Timing Discipline:** `jev-latest`'s low 2-option pass rate (`41.0%` vs. Gemini's `67.5%`) meant it burned instants, Flash creatures, draw spells, and combat tricks on its own main phase—explaining why Gemini beat Jev `15–5` (`p = 0.0414`) in long-horizon `2009 Jund vs. UW Control` during `v4_series`, and why adding explicit timing cues (end-step draw/Flash discipline, precombat Raid/`Chart a Course` deferral, combat-trick timing) produced some of Sprint 2's largest win-rate jumps.

---

### 2.4 The Attention-Locality Law: Option-Attached Facts vs. Global Strategy Prose

To test whether domain-specific prompting beats universal MTG mechanics, we ran controlled duplicate-bridge mirror-paired A/B trials comparing **global strategy coaching** (`strategy_guide`) against **pure general-MTG prompts** on identical seeds and decks:

| Experiment (Mirror-Paired on Identical Seeds) | Games | Record (Treatment – Control) | Win % | Decisive 2–0 Sweeps | Exact Two-Sided `p` |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Verbose Deck/Matchup Guide (`coached_v7`) vs. Uncoached** | 56 | 22–34 | 39.3% | **0 – 6** | `0.0313` |
| **8-Word Role Tag (`short_role_v8`) vs. Uncoached** | 56 | 25–31 | 44.6% | **1 – 4** | `0.3750` |
| **Pooled Static Coaching vs. Pure General MTG** | **112** | **47–65** | **42.0%** | **1 – 10** | **`0.0117` (Hurts)** |
| **Locally Computed Option-Attached Facts (`v17 + v18`) vs. `v4_baseline`** | **528** | **315–213** | **59.7%** | **64 – 13** | **`3.02 × 10⁻⁹` (Helps)** |

**Why global prose hurts while option-attached facts win:**
- Without chain-of-thought reasoning, a single-pass model cannot "execute" an abstract strategic paragraph ("save removal for Siege Rhino; play the control role"). Instead, off-board card names and global directives compete for attention with immediate board features and induce over-anchoring (passing winnable turns waiting for cards named in the guide).
- By contrast, computing exact rules consequences deterministically in Elixir and attaching them **directly onto the relevant option string**—e.g. `[LETHAL — WINS THE GAME!]`, `[HARD COUNTER — stops opp's Bituminous Blast!]`, `[FREE KILL — yours survives]`, `[KILLS IT (combined with pending stack damage)!]`, `[CRITICAL: only 1 land — DO NOT bottom!]`, `[COST-REDUCED to 1 mana!]`, `[PERMANENTLY DESTROYS TOKEN!]`—offloads multi-step arithmetic from the single forward pass and places the decisive feature right inside the option representation the scoring head evaluates.
- Live telemetry across 264 `general_v18` replays confirms near-ceiling adherence to option-attached tags: **`90/90` (100%)** hard counters cast, **`36/36` (100%)** curve-aware shockland choices, **`85/90` (94.4%)** cost-reduced spells cast, **`62/71` (87.3%)** good-turn tapland plays, **`0/38` (0%)** scarce-land mulligan bottoms (down from `22.7%` in `v4`), **`0`** early `Arcbound Ravager` land sacrifices, and **`100%`** `Thought Scour` self-mill targeting (up from `0%`).

---

### 2.5 Multi-Question Shared-State Inference & Order-Reversal Ensembling

We implemented and ablated both **2-call adaptive order-reversal debiasing** (`debias_margin: 0.20`) and **single-call multi-question shared-state inference** (`shared_choice_mode: :debias | :factored | :score_only | :score_ensemble`, supported natively by Jev's multi-question API):

| Inference Variant vs. Single-Pass Control | Games | Record | Win % | Sweeps | Token Overhead | Verdict |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| Adaptive 2-call `debias_margin: 0.20` (`v9` vs `v8` + `v10` unseen) | 104 | 53–51 | 51.0% | 5–4 | +24% calls | Neutral — default `0.0` |
| Single-call `:debias` (forward + reversed) vs `v11` / `v13` | 112 | 57–55 | 50.9% | 9–8 | +13–20% tok | Neutral — opt-in |
| Single-call `:factored` (act-vs-pass + action) vs `v11` | 56 | 28–28 | 50.0% | 2–2 | +22% tok | Neutral — opt-in |
| Single-call `:score_only` (per-option Likert ratings) vs `v11` | 56 | 28–28 | 50.0% | 3–3 | +5% tok | Neutral — opt-in |
| Single-call `:score_ensemble` (choice + Likert) vs `v11` | 56 | 29–27 | 51.8% | 2–1 | +43% tok | Marginal — opt-in |
| `crackback_hint?: true` (attacker crackback warning) vs `v13` | 56 | 28–28 | 50.0% | 3–3 | ~0% | Neutral — default `false` |

**Takeaway:** Positional bias is real (`Section 2.1`), yet explicitly cancelling it via double-querying or multi-question ensembling produced negligible win-rate lift once option spaces were clean and annotated. Positional bias mostly tips genuine near-ties; fixing projection blind spots, pruning illegal/dominated actions, and surfacing exact board math yields 10× more strength per token. All multi-question modes remain cleanly available as opt-in flags on [`DecisionClient`](../lib/preme_agents/decision_client.ex).

---

### 2.6 Projection & Action-Space Blind Spots Masquerading as Model Errors

Repeated replay forensics showed that the worst "AI blunders" almost always traced back to missing state or noisy legal-action surfaces:
- **Public summoning sickness:** PREME's public projection keeps `summoning_sick?` internal; tracking battlefield entry transitions publicly in `DecisionClient` immediately unlocked `[sick]` tags, summoning-sick self-pump pruning (`Putrid Leech`), and fresh-manland pruning.
- **CR 708.5 face-down morph identity:** PREME exposes `obj.face_up` to a morph's controller, but earlier observations displayed `"Face-down 2/2"`—hiding that the morph was actually `Exalted Angel (4/5)`.
- **Card text & history truncation:** Raising ability truncation (`180 → 520` chars) exposed planeswalker ultimates and multi-ability permanents (`Jace TMS`, `Umezawa's Jitte`, `Elspeth`), while replacing generic `"activated ability"` log entries with actual card names restored temporal context.
- **Unpayable & no-op legal actions:** Adding color-pip mana checks, `Menace` multi-blocking, buyback discard-cost checks, unaffordable kicker auto-decline, empty-board removal/`Oblivion Ring` pruning, and manland self-tap exclusion dropped heuristic fallbacks from **0.93/game (`v0`)** to **0.00/game across 2,800+ `v4–v18` games** and eliminated almost all cancelled actions.

---

## 3. Empirical Evaluation Summary (`v0 → v18`)

### Methodology: Duplicate-Bridge Mirror Pairing
To cancel shuffle, die-roll, and Game-1 deck-skew variance, A/B evaluations run matched pairs on the **exact same RNG seed** with `deck1` in `seat1` and `deck2` in `seat2`, swapping Profile A and Profile B across games. Every pair yields an exact outcome: **A 2–0 sweep**, **1–1 split**, or **B 2–0 sweep**. Statistical significance is computed via exact two-sided binomial tests on decisive 2–0 sweeps.

### 3.1 Head-to-Head Model Baseline (`v4_series`, N = 140, 7 Classics, 0 Fallbacks)

| Model | Record (W–L–D) | Win % | Mulligans / Game | Calls / Game | Avg Latency | Tokens / Call | Fallbacks |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`gemini-decision-2`** | **79–61–0** | **56.4%** | 0.49 | 45.4 | 247 ms | 1,055 | **0** |
| **`jev-latest`** | 61–79–0 | 43.6% | 0.19 | 33.7 | 106 ms | 1,296 | **0** |

*Notable splits:* Gemini won `2009 Jund vs. UW Control` (`15–5`, `p = 0.0414`), `2004 Affinity vs. UW Control` (`13–7`), `Zoo vs. Orzhov` (`12–8`), and `Pauper Terror vs. Burn` (`12–8`); Jev won `2015 Jeskai vs. Abzan` (`12–8`, `6–4` both sides) and `1998 Draw-Go vs. White Weenie` (`11–9`), and tied `Goblins vs. Elves` (`10–10`). On upgraded `v10` across the 4 unseen Foundations matchups (`N = 14` before free-tier daily quota capped Gemini), `Jev v10` led `Gemini v10` **`8–6` (57.1%, `2–1` sweeps)**, and `Gemini v8` beat `Gemini v4_baseline` **`7–5` (58.3%, `1–0` sweeps)** on paired Classics + Unseen games, confirming the general-MTG harness gains transfer across both model families.

### 3.2 Harness Strength Progression (`v11 → v18`, 2,112 Sprint 2 Games, 0 Fallbacks)

#### A. Mirror-Paired vs. Frozen `v4_baseline` (14 Matchups: 7 Classics + 3 Cross-Era + 4 Unseen Foundations)

*Note: `v4_baseline` runs inside the compiled HEAD binary with prompt/decision toggles off (`anti_vote_split?: false`, `mulligan_summary?: false`, `tactical_hints?: false`, `combat_math?: false`), so it already inherits structural `ActionDedup`/`CoordinatedDecision`/`SmartPass` upgrades. Win rates below therefore measure the prompt & tactical-annotation lift alone.*

| Iteration | Games | Record (A–B–D) | Win % | Decisive Sweeps | Sweep % | Exact Two-Sided `p` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **`general_v11`** *(Sprint 1 end, Classics+Unseen)* | 104 | 55–48–1 | 53.4% | 6–3 | 66.7% | `0.508` |
| **`general_v13`** | 180 | 101–78–1 | 56.4% | 18–7 | 72.0% | `4.33 × 10⁻²` |
| **`general_v14`** | 180 | 110–70–0 | 61.1% | 26–6 | 81.3% | `5.35 × 10⁻⁴` |
| **`general_v15`** | 180 | 111–69–0 | 61.7% | 26–5 | 83.9% | `1.92 × 10⁻⁴` |
| **`general_v16`** | 180 | 112–68–0 | 62.2% | 25–3 | 89.3% | `2.74 × 10⁻⁵` |
| **`general_v17`** | 264 | 157–107–0 | 59.5% | 32–7 | 82.1% | `7.03 × 10⁻⁵` |
| **`general_v18`** *(HEAD)* | 264 | **158–106–0** | **59.8%** | **32–6** | **84.2%** | **`2.43 × 10⁻⁵`** |
| **Pooled `v17 + v18` vs. `v4_baseline`** | **528** | **315–213–0** | **59.7%** | **64–13** | **83.1%** | **`3.02 × 10⁻⁹`** |

#### B. External Anchor vs. Deterministic `Heuristic` Bot (All 11 Matchups, Identical Seed Base)

*Unlike `v4_baseline`, PREME's deterministic `Heuristic` bot is completely fixed across iterations, capturing the full end-to-end gain of structural + prompt improvements combined.*

| Iteration | Full Series | Record | Win % | Sweeps | Exact `p` | Identical 44g Subset (`g01..g04`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **`general_v11`** *(Sprint 1 end)* | 44g | 21–23–0 | 47.7% | 2–3 | `1.00` | `21–23–0` (`47.7%`, `2–3` swp) |
| **`general_v13`** | 44g | 25–19–0 | 56.8% | 4–1 | `0.375` | `25–19–0` (`56.8%`, `4–1` swp) |
| **`general_v14`** | 88g | 53–35–0 | 60.2% | 11–2 | `2.25 × 10⁻²` | `25–19–0` (`56.8%`, `4–1` swp) |
| **`general_v15`** | 88g | 51–37–0 | 58.0% | 11–4 | `0.118` | `26–18–0` (`59.1%`, `5–1` swp) |
| **`general_v16`** | 88g | 54–34–0 | 61.4% | 12–2 | `1.29 × 10⁻²` | `25–19–0` (`56.8%`, `5–2` swp) |
| **`general_v17`** | 110g | **71–38–1** | **65.1%** | **18–2** | **`4.02 × 10⁻⁴`** | **`28–15–1` (`65.1%`, `7–1` swp)** |
| **`general_v18`** *(HEAD)* | 110g | **69–40–1** | **63.3%** | **18–4** | **`4.34 × 10⁻³`** | `23–21–0` (`52.3%`, `4–3` swp) |
| **Pooled `v17 + v18` vs. `Heuristic`** | **220g** | **140–78–2** | **64.2%** | **36–6** | **`2.83 × 10⁻⁶`** | **+16–17 pp end-to-end gain** |

#### C. Final `general_v18` Per-Matchup Record

| Suite / Matchup | `v18` vs. `v4_baseline` | `v18` vs. `Heuristic` |
| :--- | :---: | :---: |
| **Classics (7 matchups, 140g / 70g)** | **86–54 (61.4%, `19–3` swp — 7/7 winning!)** | **45–24–1 (65.2%, `14–4` swp)** |
| · 1998 Draw-Go vs. White Weenie | 11–9 (`2–1` swp) | 5–5 (`0–0` swp) |
| · 2004 Affinity vs. UW Control | 15–5 (`5–0` swp) | 7–3 (`2–0` swp) |
| · 2006 PT Honolulu Zoo vs. Orzhov | 13–7 (`3–0` swp) | 6–3–1 (`1–0` swp) |
| · 2009 Jund vs. UW Control | 12–8 (`2–0` swp) | 4–6 (`2–3` swp) |
| · 2015 Jeskai Tempo vs. Abzan Midrange | 12–8 (`3–1` swp) | 9–1 (`4–0` swp) |
| · Classic Goblins vs. Elves | 12–8 (`3–1` swp) | 7–3 (`2–0` swp) |
| · Pauper Mono-U Terror vs. Fireblast Burn | 11–9 (`1–0` swp) | 7–3 (`3–1` swp) |
| **Cross-Era Unseen (3 matchups, 60g)** | **37–23 (61.7%, `7–0` swp — 0 `v4` sweeps)** | — |
| · 2004 Affinity vs. Pauper Fireblast Burn | 16–4 (`6–0` swp) | — |
| · 2015 Jeskai Tempo vs. 2009 UW Control | 10–10 (`0–0` swp) | — |
| · 2009 Jund vs. 2015 Abzan Midrange | 11–9 (`1–0` swp) | — |
| **Unseen Foundations (4 matchups, 64g / 40g)** | **35–29 (54.7%, `6–3` swp)** | **24–16 (60.0%, `4–0` swp — 0 Heur sweeps)** |
| · Mono-White Cats vs. Mono-Red Aggro | 6–10 (`0–2` swp) | 5–5 (`0–0` swp) |
| · Mono-Green Elves vs. Dimir Reanimator | 11–5 (`4–1` swp) | 6–4 (`1–0` swp) |
| · Dimir Reanimator vs. Mono-Blue Tempo | 9–7 (`1–0` swp) | 7–3 (`2–0` swp) |
| · Mono-Blue Tempo vs. Mono-Red Aggro | 9–7 (`1–0` swp) | 6–4 (`1–0` swp) |

---

## 4. Harness Architecture Upgrades (`Iterations 1–18`)

All upgrades are 100% general MTG, rules-legal, strictly hidden-information-safe (reading only `Preme.Projection.for_player/2` and public/CR 708.5 fields), and covered by **39 ExUnit tests**:

- **Observations & Public Tracking ([`ModelContext`](../lib/preme_agents/model_context.ex), [`DecisionClient`](../lib/preme_agents/decision_client.ex)):** Public summoning-sickness tracking across battlefield transitions; CR 708.5 controller `face_up` morph visibility; full ability text (`520` chars) with spent one-shot ETB stripping; actual source card names in `RECENT PLAYS`; opening-hand mulligan summaries (ignoring reanimation targets); selective library listing; distinct Legend-Rule labels; opponent end-step mana utilization header.
- **Action Deduplication & Legality Pruning ([`ActionDedup`](../lib/preme_agents/action_dedup.ex)):** Color-pip-aware unpayable-cast pruning (including Convoke/Delve/Elf/Goblin mana sources); empty-board targeted removal & ETB-exile enchantment (`Oblivion Ring`) pruning; empty-hand discard & empty-stack `Dive Down` / `Regenerate` / harmless-trigger pruning; summoning-sick & solo-subtype self-pump pruning; zero-attacker/postcombat temp-pump pruning; manland self-tap & fresh-manland pruning; `Rainbow Efreet` phase-out pruning (preserving `Nevinyrral's Disk` wipe combo); pure-buff Aura & `Pacifism` empty-board guards.
- **Coordinated Combat & Tactical Math ([`CoordinatedDecision`](../lib/preme_agents/coordinated_decision.ex), [`DecisionClient`](../lib/preme_agents/decision_client.ex)):** Full `Menace`, `First Strike`, `Double Strike`, `Deathtouch`, `Trample`, `Indestructible`, `Vigilance`, and net `Lifelink` combat simulation; exact `guaranteed_damage_through_blocks/3` lethal math; dominated multi-block pruning; model-driven `:assign_combat_damage`, `:order_triggers`, and `:divide_among_targets` handlers; pending stack-damage kill checks; combined burn-in-hand lethal detection; sweeper net-value math; hard/soft counterspell & `Power Sink` open-mana math; bounce token/ETB tags; cost-reduced spell effective-cost tags; tapland/shockland curve sequencing; `Arcbound Ravager` & `Fireblast` land-sacrifice guards; `Thought Scour` self-mill & graveyard reanimation target tags; `choose_modes` and `discard`/`mulligan_bottom` option hints.
- **Choice Framing, SmartPass & Reliability ([`DecisionClient`](../lib/preme_agents/decision_client.ex), [`SmartPass`](../lib/preme_agents/smart_pass.ex), [`Recorder`](../lib/preme_agents/recorder.ex)):** Explicit 2-way `ask_choice` for `Scry 1`/`Surveil 1` and shockland `Pay 2 life`; conditioned sequential multi-card picks; adaptive anti-vote-splitting; strictly-upside zero-cost `confirm_may` auto-accept; unaffordable kicker & buyback auto-decline; quiet-step & zero-blocker `SmartPass` (preserving untap pings and self-wipe responses); manland self-tap exclusion in auto-payment; fail-fast on HTTP 429 with `Retry-After > 60s`; per-seat `:seat1_client_opts`/`:seat2_client_opts` for A/B experimentation.

---

## 5. Practitioner Checklist for Single-Pass Decision-Model Harnesses

1. **Always shuffle option order per call**—never anchor `"Pass"` or `"Decline"` in slot 0 or the final slot.
2. **Avoid binary `ask_noul` for non-trivial trade-offs**; use explicit 2-option `ask_choice` with concrete trade-off labels on both options.
3. **Attach computed facts directly to options, not to global strategy preambles.** Global coaching prose dilutes single-pass attention and hurts win rate.
4. **Deduplicate symmetric options and prune dominated/unpayable actions** to shrink option count `n` and prevent flat-entropy plurality vote-splitting.
5. **Guard passive plurality wins (`p_pass < 0.50`)** when a model exhibits high entropy across multiple valid proactive lines.
6. **Audit "stupid" plays against raw wire prompts before tuning prompts**—hidden projection gaps (summoning sickness, morph identity, truncation, legality) routinely masquerade as model weakness.
7. **Evaluate changes with duplicate-bridge mirror pairing AND a fixed external anchor** (`Heuristic`), testing both seen and unseen decks to catch overfitting.
8. **Skip multi-call ensembling/reversal by default** once options are clean and annotated—reserve extra inference budgets for true lookahead/rollout evaluation.
