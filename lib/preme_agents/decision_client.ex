defmodule PremeAgents.DecisionClient do
  @moduledoc """
  Instrumented decision-model client for **TypeSafe Jev** (`api.typesafe.ai/v1/systemone`),
  **Google Gemini Decisions** (`generativelanguage.googleapis.com/v1beta/decisions`), and
  a local `:heuristic` demo/fallback engine.

  Every real decision returns `{answer, decision_trace, next_ctx}` where
  `decision_trace` carries the exact options weighed and calibrated
  probabilities/scores for the PREME TV "Model Brain" broadcast panel.
  """

  alias Preme.ManaCost
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.StateFormatter
  alias Preme.Templates.CreatureTypes
  alias PremeAgents.ActionDedup
  alias PremeAgents.CoordinatedDecision
  alias PremeAgents.ModelContext
  alias PremeAgents.PaymentBounds

  @gemini_endpoint ~c"https://generativelanguage.googleapis.com/v1beta/decisions"
  @jev_endpoint ~c"https://api.typesafe.ai/v1/systemone"
  @default_gemini_model "gemini-decision-2"
  @default_jev_model "jev-latest"
  @max_choice_options 255
  @max_scorer_reason_len 120
  @library_relevant_prompts [
    :mulligan,
    :mulligan_bottom,
    :scry,
    :surveil,
    :search_library,
    :choose_objects,
    :order_library_cards,
    :choose_cast_from_exile,
    :choose_card_name,
    :choose_starting_player
  ]
  @opp_unseen_relevant_prompts [
    :mulligan,
    :mulligan_bottom,
    :scry,
    :surveil,
    :search_library,
    :choose_objects,
    :order_library_cards,
    :choose_cast_from_exile,
    :choose_card_name,
    :choose_starting_player,
    :declare_attackers,
    :declare_blockers,
    :choose_modes,
    :discard
  ]

  @type backend :: :jev | :gemini | :heuristic | :local

  @type option_entry :: %{
          label: String.t(),
          prob: float() | nil,
          score: float() | nil,
          chosen?: boolean()
        }

  @type sub_decision :: %{
          optional(:question_key) => String.t(),
          optional(:question_keys) => [String.t()],
          optional(:choice_probabilities) => %{String.t() => float() | nil},
          optional(:chosen_key) => String.t(),
          optional(:yes_answer) => boolean(),
          optional(:yes_prob) => float() | nil,
          optional(:metric) => :probability | :score | :yes_no | :heuristic,
          optional(:kind) => atom(),
          optional(:fallback?) => boolean(),
          optional(:fallback_reason) => String.t() | nil,
          subject: String.t(),
          chosen_label: String.t(),
          top_prob: float() | nil,
          options: [option_entry()]
        }

  @type prompt_request :: %{
          field: String.t(),
          model: String.t(),
          observation: String.t(),
          questions: map(),
          label: String.t() | nil
        }

  @type decision_trace :: %{
          optional(:question_key) => String.t(),
          optional(:question_keys) => [String.t()],
          optional(:choice_probabilities) => %{String.t() => float() | nil},
          optional(:chosen_key) => String.t(),
          optional(:yes_answer) => boolean(),
          optional(:yes_prob) => float() | nil,
          optional(:summoning_sick_ids) => [integer()],
          player_id: String.t(),
          player_name: String.t(),
          backend: backend(),
          model: String.t(),
          deck_name: String.t(),
          turn: non_neg_integer(),
          phase: atom(),
          step: atom(),
          kind: atom(),
          headline: String.t(),
          question: String.t(),
          metric: :probability | :score | :yes_no | :heuristic,
          options: [option_entry()],
          sub_decisions: [sub_decision()],
          prompt_requests: [prompt_request()],
          latency_ms: non_neg_integer(),
          input_tokens: non_neg_integer(),
          sampled_non_top?: boolean(),
          fallback?: boolean(),
          fallback_reason: String.t() | nil
        }

  @recorded_option_defaults %{
    temperature: 0.0,
    debias_margin: 0.0,
    combat_math?: true,
    anti_vote_split?: true,
    optional_x_sources: :auto
  }

  @recorded_option_keys [
    :temperature,
    :debias_margin,
    :combat_math?,
    :anti_vote_split?,
    :optional_x_sources
  ]

  @unrecorded_option_keys [
    :deck_strategy,
    :opponent_deck_strategy,
    :seed,
    :tactical_hints?,
    :mulligan_summary?,
    :tactical_snapshot?,
    :crackback_hint?,
    :shared_choice_mode,
    :strategy_guide,
    :known_opp_hand,
    :deck_name,
    :deck_cards,
    :deck_card_names,
    :opponent_deck_name,
    :opponent_deck_cards
  ]

  @doc """
  Decision-affecting client options persisted in `replay.decision_options[seat_id]`.
  """
  @spec recorded_option_keys() :: [atom()]
  def recorded_option_keys, do: @recorded_option_keys

  @doc """
  Default values for `recorded_option_keys/0`, used when replaying or reading
  historical recordings that predate newer keys such as `:anti_vote_split?`.
  """
  @spec recorded_option_defaults() :: map()
  def recorded_option_defaults, do: @recorded_option_defaults

  @doc """
  Behavior-changing `DecisionClient.new_ctx/1` options not persisted in
  `replay.decision_options`, which `Recorder` flags in `replay.unrecorded_options`.
  """
  @spec unrecorded_option_keys() :: [atom()]
  def unrecorded_option_keys, do: @unrecorded_option_keys

  @spec new_ctx(keyword()) :: map()
  def new_ctx(opts \\ []) do
    requested_backend = Keyword.get(opts, :backend, :heuristic)
    {api_key, default_model} = resolve_credentials(requested_backend, opts)
    backend = resolve_effective_backend(requested_backend, api_key, opts)

    %{
      backend: backend,
      api_key: api_key,
      model: Keyword.get(opts, :model, default_model),
      player_name: Keyword.get(opts, :player_name, default_player_name(backend)),
      deck_name: Keyword.get(opts, :deck_name, ""),
      temperature: Keyword.get(opts, :temperature, 0.0),
      tpm_limit: Keyword.get(opts, :tpm_limit, default_tpm_limit(backend)),
      pacer_pid: Keyword.get(opts, :pacer_pid),
      http_fun: Keyword.get(opts, :http_fun),
      local_scorer: Keyword.get(opts, :local_scorer),
      determinize_fn: Keyword.get(opts, :determinize_fn),
      rng: :rand.seed_s(:exsss, Keyword.get(opts, :seed, 1)),
      card_store: Keyword.get(opts, :card_store),
      deck_card_names: Keyword.get(opts, :deck_card_names, []),
      deck_cards: Keyword.get(opts, :deck_cards, []),
      deck_strategy: Keyword.get(opts, :deck_strategy, ""),
      opponent_deck_name: Keyword.get(opts, :opponent_deck_name, ""),
      opponent_deck_cards: Keyword.get(opts, :opponent_deck_cards, []),
      opponent_deck_strategy: Keyword.get(opts, :opponent_deck_strategy, ""),
      known_opp_hand: Keyword.get(opts, :known_opp_hand, []),
      anti_vote_split?: Keyword.get(opts, :anti_vote_split?, true),
      mulligan_summary?: Keyword.get(opts, :mulligan_summary?, true),
      tactical_hints?: Keyword.get(opts, :tactical_hints?, true),
      combat_math?: Keyword.get(opts, :combat_math?, true),
      crackback_hint?: Keyword.get(opts, :crackback_hint?, false),
      tactical_snapshot?: Keyword.get(opts, :tactical_snapshot?, false),
      debias_margin: Keyword.get(opts, :debias_margin, 0.0),
      optional_x_sources: Keyword.get(opts, :optional_x_sources, :auto),
      shared_choice_mode: Keyword.get(opts, :shared_choice_mode, :single),
      strategy_guide: Keyword.get(opts, :strategy_guide),
      stats: %{
        api_calls: 0,
        input_tokens: 0,
        total_latency_ms: 0,
        api_errors: 0,
        retries: 0,
        fallbacks: 0,
        last_error: nil
      }
    }
  end

  defp resolve_credentials(:jev, opts) do
    key =
      Enum.find(
        [opts[:api_key], System.get_env("JEV_KEY"), System.get_env("TYPESAFE_API_KEY")],
        &present?/1
      )

    {key, @default_jev_model}
  end

  defp resolve_credentials(:gemini, opts) do
    {Keyword.get(opts, :api_key) || System.get_env("GEMINI_API_KEY"), @default_gemini_model}
  end

  defp resolve_credentials(:heuristic, _opts), do: {nil, "heuristic"}
  defp resolve_credentials(:local, _opts), do: {nil, "local-ml"}

  defp resolve_effective_backend(backend, api_key, opts) when backend in [:jev, :gemini] do
    has_key? = present?(api_key)
    if has_key? or not is_nil(Keyword.get(opts, :http_fun)), do: backend, else: :heuristic
  end

  defp resolve_effective_backend(:local, _api_key, opts) do
    if is_function(Keyword.get(opts, :local_scorer), 1), do: :local, else: :heuristic
  end

  defp resolve_effective_backend(backend, _api_key, _opts), do: backend

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc "Whether a provider is available without falling back to a local player."
  def available?(backend, opts \\ []) do
    {key, _} = resolve_credentials(backend, opts)
    resolve_effective_backend(backend, key, opts) == backend
  end

  defp default_tpm_limit(:gemini), do: 45_000
  defp default_tpm_limit(_), do: 0

  @spec start_pacer(non_neg_integer() | nil) :: pid() | nil
  def start_pacer(nil), do: nil
  def start_pacer(0), do: nil

  def start_pacer(tpm_limit) when is_integer(tpm_limit) and tpm_limit > 0 do
    {:ok, pid} = Agent.start_link(fn -> %{limit: tpm_limit, window: []} end)
    pid
  end

  @doc """
  Updates the legally tracked `known_opp_hand` notepad inside `ctx` from
  player-filtered events observed by `viewer_id`.
  """
  @spec update_known_opp_hand(map(), [map()], String.t()) :: map()
  def update_known_opp_hand(ctx, events, viewer_id) when is_map(ctx) and is_list(events) do
    updated =
      ModelContext.update_known_opp_hand(Map.get(ctx, :known_opp_hand, []), events, viewer_id)

    Map.put(ctx, :known_opp_hand, updated)
  end

  # The engine projects keyword sets as lists. VM atom allocation can change
  # their order, and StateFormatter embeds that order in option text.
  @doc false
  def stable_keywords(proj) do
    proj =
      proj
      |> sort_zones([:battlefield, :stack, :exile, :command, :entering_battlefield])
      |> sort_prompt_keywords()

    case proj do
      %{players: players} ->
        %{
          proj
          | players:
              Map.new(players, fn {pid, p} ->
                p =
                  p
                  |> sort_zones([:hand, :graveyard])
                  |> sort_library_top_keywords()

                {pid, p}
              end)
        }

      _ ->
        proj
    end
  end

  defp sort_library_top_keywords(%{library: %{top: %{} = top} = lib} = player) do
    %{player | library: %{lib | top: sort_card_keywords(top)}}
  end

  defp sort_library_top_keywords(player), do: player

  defp sort_prompt_keywords(%{pending_prompt: %{} = prompt} = proj) do
    %{proj | pending_prompt: sort_single_prompt_keywords(prompt)}
  end

  defp sort_prompt_keywords(proj), do: proj

  defp sort_single_prompt_keywords(prompt) when is_map(prompt) do
    prompt = sort_zones(prompt, [:revealed_cards])

    case prompt do
      %{options: %{} = opts} ->
        %{
          prompt
          | options:
              sort_zones(opts, [
                :cards,
                :candidates,
                :library,
                :face_up,
                :revealed_hand,
                :looked_hand,
                :hand
              ])
        }

      _ ->
        prompt
    end
  end

  defp reject_broadcast_projection!(%{broadcast?: true}, caller) do
    raise ArgumentError,
          "#{caller} requires a player-scoped projection from Preme.Projection.for_player/2, got a broadcast projection (broadcast?: true)"
  end

  defp reject_broadcast_projection!(_proj, _caller), do: :ok

  defp sort_card_keywords(%{keywords: [_, _ | _] = kws} = obj),
    do: %{obj | keywords: Enum.sort(kws)}

  defp sort_card_keywords(obj), do: obj

  defp sort_zones(view, keys) do
    Enum.reduce(keys, view, fn key, acc ->
      case Map.get(acc, key) do
        [_ | _] = cards ->
          Map.put(acc, key, Enum.map(cards, &sort_card_keywords/1))

        _ ->
          acc
      end
    end)
  end

  @spec choose_action(map(), [term()], [map()], map()) ::
          {term(), decision_trace() | nil, map()}
  def choose_action(proj, legal_actions, recent_events, ctx) do
    reject_broadcast_projection!(proj, "DecisionClient.choose_action/4")
    proj = stable_keywords(proj)
    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: :priority})

    actionable =
      legal_actions
      |> Enum.reject(fn
        :concede -> true
        {:activate_mana_ability, _, _} -> true
        _ -> false
      end)
      |> ActionDedup.prune_redundant_actions(proj)

    case actionable do
      [] ->
        {:pass_priority, nil, ctx}

      [only] ->
        {only, nil, ctx}

      many ->
        decide_priority_action(proj, legal_actions, many, recent_events, ctx)
    end
  end

  defp decide_priority_action(proj, legal_actions, candidates, recent_events, ctx) do
    items =
      candidates
      |> ActionDedup.dedup_legal_actions(proj, &pretty_legal_action/2)
      |> Enum.take(@max_choice_options)

    if ctx.backend == :heuristic do
      {chosen, next_ctx} = Heuristic.choose_action(proj, legal_actions, recent_events, ctx)

      trace =
        build_heuristic_choice_trace(
          proj,
          :priority,
          "Priority decision",
          items,
          chosen,
          next_ctx
        )

      {chosen, trace, next_ctx}
    else
      tactical? = Map.get(ctx, :tactical_hints?, true)
      items = if tactical?, do: annotate_priority_items(items, proj), else: items

      land_hint =
        if proj.active_player_id == proj.viewer_id and
             proj.phase in [:precombat_main, :postcombat_main] and
             Enum.any?(items, fn {act, _, _} ->
               match?({:play_land, _}, act) or match?({:play_land, _, _}, act)
             end) do
          " FREE land drop available — playing a land is almost always right."
        else
          ""
        end

      extra_cautions = priority_contextual_cautions(items, proj, tactical?)

      qspec = %{
        proj: proj,
        input:
          ModelContext.format_view(proj, Map.put(ctx, :include_my_library?, false), recent_events),
        qkey: "action",
        kind: :priority,
        question: "Priority decision",
        instructions:
          "You are #{proj.viewer_id} playing Magic to win. Choose the best legal action: " <>
            "play lands and cast threats on your main phase; use removal/burn/counters/pings to kill threats, stop key spells, or push lethal; " <>
            "otherwise pass rather than wasting reactive cards." <> extra_cautions <> land_hint
      }

      ask_choice(qspec, items, ctx, fn c ->
        Heuristic.choose_action(proj, legal_actions, recent_events, bump_fallback(c))
      end)
    end
  end

  @spec answer_prompt(map(), map(), [map()], map()) ::
          {term(), decision_trace() | nil, map()}
  def answer_prompt(proj, %{kind: kind} = prompt, recent_events, ctx) do
    reject_broadcast_projection!(proj, "DecisionClient.answer_prompt/4")

    case PaymentBounds.forced_answer(prompt) do
      {:ok, forced} ->
        {forced, nil, ctx}

      :none ->
        if ctx.backend == :heuristic do
          answer_prompt_heuristic(proj, prompt, recent_events, ctx)
        else
          proj = stable_keywords(proj)
          prompt = sort_single_prompt_keywords(prompt)
          opts = prompt[:options] || %{}
          ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: nil})

          view_ctx =
            ctx
            |> Map.put(:include_my_library?, kind in @library_relevant_prompts)
            |> Map.put(:include_opp_unseen?, kind in @opp_unseen_relevant_prompts)

          input =
            (ModelContext.format_view(proj, view_ctx, recent_events) <>
               "\n\nPENDING PROMPT (#{kind}): #{Map.get(prompt, :message, "")}")
            |> append_earlier_choices(Map.get(opts, :earlier_choices), proj)

          fallback = fn c ->
            heuristic_prompt(proj, prompt, recent_events, bump_fallback(c))
          end

          dispatch_prompt(kind, proj, prompt, opts, input, ctx, fallback)
        end
    end
  end

  @doc false
  @spec fallback_prompt_candidates(map(), map(), term()) :: [{term(), atom()}]
  def fallback_prompt_candidates(
        proj,
        %{kind: kind, payment_bounds: %{kind: kind} = bounds} = prompt,
        rejected_answer
      )
      when kind in [:choose_x, :choose_squad] do
    plan = numeric_choice_plan(kind, proj, prompt, bounds)
    pref = raw_heuristic_preference(proj, prompt)
    reachable = rank_numeric_values(plan.reachable, pref)
    unknown = rank_numeric_values(plan.unknown_offered, pref)

    numeric_cands =
      Enum.map(reachable ++ unknown, fn v -> {v, :heuristic} end)

    cancel_opt = if Map.get(prompt, :cancellable?, false), do: [{:cancel, :cancel}], else: []

    (numeric_cands ++ cancel_opt)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reject(fn {ans, _src} -> ans == rejected_answer end)
  end

  def fallback_prompt_candidates(proj, prompt, rejected_answer) do
    if PaymentBounds.optional_x_prompt?(prompt) and
         match?(
           {tag, _} when tag in [:attempt, :respond_fail_closed],
           PaymentBounds.classify_optional_x_answer(prompt, rejected_answer)
         ) do
      # Never turn a rejected explicit optional-X payment into a decline,
      # smaller X, or wider source policy.
      []
    else
      {heur_ans, _} = heuristic_prompt(proj, prompt, [], %{})

      extras =
        case prompt.kind do
          :choose_cast_from_exile -> [{heur_ans, :heuristic}, {:done, :empty}]
          :choose_squad -> [{heur_ans, :heuristic}, {0, :empty}]
          :pay_optional_cost -> [{heur_ans, :heuristic}, {false, :empty}]
          :confirm_may -> [{heur_ans, :heuristic}, {false, :empty}]
          :declare_blockers -> [{heur_ans, :heuristic}, {%{}, :empty}]
          :declare_attackers -> [{heur_ans, :heuristic}, {%{}, :empty}]
          _ -> [{heur_ans, :heuristic}]
        end

      cancel_opt = if Map.get(prompt, :cancellable?, false), do: [{:cancel, :cancel}], else: []

      (extras ++ cancel_opt)
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reject(fn {ans, _src} -> ans == rejected_answer end)
    end
  end

  # --- Prompt Dispatch ---

  defp dispatch_prompt(:choose_starting_player, proj, _prompt, opts, input, ctx, fallback) do
    viewer = proj.viewer_id
    players = Map.get(opts, :players) || Map.get(opts, :candidates, [])

    items =
      Enum.map(players, fn pid ->
        if pid == viewer,
          do: {pid, "Play first (#{pid} goes first)", "Play first"},
          else: {pid, "Draw first (let #{pid} go first)", "Draw first"}
      end)

    qspec = %{
      proj: proj,
      input: input,
      qkey: "play_draw",
      kind: :play_draw,
      question: "Play or draw?",
      instructions:
        "You won the die roll. Should you play first or draw first? In almost all constructed Magic matchups, playing first is favored."
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:mulligan_decision, proj, _prompt, opts, input, ctx, fallback) do
    choices = Map.get(opts, :choices, [:keep, :mulligan])

    if :mulligan in choices do
      ask_mulligan_decision(proj, opts, input, ctx, fallback)
    else
      {:keep, nil, ctx}
    end
  end

  defp dispatch_prompt(:mulligan_bottom, proj, _prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :hand) || Map.get(opts, :cards, [])
    count = Map.get(opts, :count, 1)
    tactical? = Map.get(ctx, :tactical_hints?, true)

    single_inst =
      if tactical? do
        "Which card should you put on the BOTTOM of your library? NEVER bottom a land when you only have 1-2 lands in hand (you need 2-3 lands to cast spells); bottom high-cost, off-color, or redundant spells instead, and only bottom a land if you have 4+ excess lands."
      else
        "Which card should you put on the BOTTOM of your library (choose the weakest / least castable card for your opening hand)?"
      end

    score_inst =
      if tactical? do
        "How strongly should you put this card on the BOTTOM of your library (higher = worse to keep in opening hand; score scarce lands very low and high-cost or off-color spells high)?"
      else
        "How strongly should you put this card on the BOTTOM of your library (higher = worse to keep in opening hand)?"
      end

    answer_card_selection(
      %{
        proj: proj,
        input: input,
        kind: :mulligan_bottom,
        qkey: "mull_bottom",
        question: "Put #{count} card#{plural(count)} on bottom",
        single_instructions: single_inst,
        score_instructions: score_inst,
        verb: "Bottom"
      },
      cards,
      {count, count},
      ctx,
      fallback
    )
  end

  defp dispatch_prompt(:declare_attackers, proj, _prompt, opts, input, ctx, fallback) do
    answer_declare_attackers(proj, input, opts, ctx, fallback)
  end

  defp dispatch_prompt(
         :declare_blockers,
         proj,
         %{choice_spec: {:combat_assign, offer}},
         _opts,
         input,
         ctx,
         fallback
       ) do
    answer_declare_blockers(proj, input, offer, ctx, fallback)
  end

  # Runner's projection-only callback lacks the engine constraints.
  defp dispatch_prompt(:declare_blockers, proj, _prompt, _opts, _input, ctx, fallback) do
    {answer, ctx} = fallback.(ctx)

    {answer,
     build_fallback_trace(proj, ctx, :blockers, "Declare blockers", "Missing combat offer"), ctx}
  end

  defp dispatch_prompt(:choose_targets, proj, _prompt, opts, input, ctx, fallback) do
    answer_choose_targets(proj, input, opts, ctx, fallback)
  end

  defp dispatch_prompt(:choose_modes, proj, _prompt, opts, input, ctx, fallback) do
    answer_choose_modes(proj, input, opts, ctx, fallback)
  end

  defp dispatch_prompt(:confirm_may, proj, prompt, opts, input, ctx, fallback) do
    raw_desc = Map.get(opts, :description) || Map.get(prompt, :message) || "optional effect"
    desc = enrich_may_description(raw_desc, proj)

    if Map.get(ctx, :tactical_hints?, true) and strictly_upside_may?(desc) do
      {true, nil, ctx}
    else
      qspec = %{
        proj: proj,
        input: input,
        qkey: "may",
        kind: :confirm_may,
        question: desc,
        instructions:
          "As #{proj.viewer_id}, should you choose YES for: #{desc}? Choose YES whenever the optional effect damages the opponent, gives you free value, a blocker, a card, or board advantage.",
        labels: {"Yes", "No"}
      }

      ask_noul(qspec, ctx, fallback)
    end
  end

  defp dispatch_prompt(:choose_kicker, proj, _prompt, opts, input, ctx, fallback) do
    cost = Map.get(opts, :kicker_cost_text, "kicker")

    case check_kicker_affordability(proj, cost) do
      {:unaffordable, _avail, _needed} ->
        {false, nil, ctx}

      {:affordable, avail, needed} ->
        hint =
          if Map.get(ctx, :tactical_hints?, true),
            do: " (You have #{avail} mana available; casting kicked costs #{needed} total mana.)",
            else: ""

        qspec = %{
          proj: proj,
          input: input,
          qkey: "kicker",
          kind: :kicker,
          question: "Pay kicker (#{cost})?",
          instructions: "Should you pay the kicker cost (#{cost})?#{hint}",
          labels: {"Pay kicker", "Cast normally"}
        }

        ask_noul(qspec, ctx, fallback)

      :unknown ->
        qspec = %{
          proj: proj,
          input: input,
          qkey: "kicker",
          kind: :kicker,
          question: "Pay kicker (#{cost})?",
          instructions: "Should you pay the kicker cost (#{cost})?",
          labels: {"Pay kicker", "Cast normally"}
        }

        ask_noul(qspec, ctx, fallback)
    end
  end

  defp dispatch_prompt(:choose_buyback, proj, prompt, opts, input, ctx, fallback) do
    cost = Map.get(opts, :buyback_cost_text, "buyback")
    msg = Map.get(prompt, :message) || "Pay buyback (#{cost})?"
    tactical? = Map.get(ctx, :tactical_hints?, true)

    case if(tactical?, do: check_buyback_affordability(proj, cost), else: :unknown) do
      {:unaffordable, _reason} ->
        {false, nil, ctx}

      {:affordable, note} ->
        qspec = %{
          proj: proj,
          input: input,
          qkey: "buyback",
          kind: :choose_buyback,
          question: "Pay buyback (#{cost})?",
          instructions:
            "As #{proj.viewer_id}, should you pay the buyback cost (#{cost}) for #{msg} to return the spell to your hand?#{note} Pay buyback when you can comfortably afford it and want repeatable value.",
          labels: {"Pay buyback", "Cast normally"}
        }

        ask_noul(qspec, ctx, fallback)

      :unknown ->
        qspec = %{
          proj: proj,
          input: input,
          qkey: "buyback",
          kind: :choose_buyback,
          question: "Pay buyback (#{cost})?",
          instructions:
            "As #{proj.viewer_id}, should you pay the buyback cost (#{cost}) for #{msg} to return the spell to your hand? Pay buyback when you can comfortably afford it and want repeatable value.",
          labels: {"Pay buyback", "Cast normally"}
        }

        ask_noul(qspec, ctx, fallback)
    end
  end

  # Resolution-time optional-amount ({X}) payments are distinguished via
  # P13's projected `{:optional_amount, spec}` descriptor, keeping P12
  # announcement choices (`:choose_x`/`:choose_squad`) and fixed optional
  # costs (`{:boolean, _}`) strictly separate.
  defp dispatch_prompt(:pay_optional_cost, proj, prompt, opts, input, ctx, fallback) do
    case PaymentBounds.optional_amount_spec(prompt) do
      {:ok, spec} ->
        case Map.get(prompt, :payment_bounds) do
          %{kind: :pay_optional_x} = bounds ->
            answer_bounded_optional_x_model(proj, prompt, spec, bounds, input, ctx, fallback)

          _ ->
            answer_unenriched_optional_x_model(proj, prompt, spec, input, ctx, fallback)
        end

      :error ->
        dispatch_fixed_optional_cost(proj, prompt, opts, input, ctx, fallback)
    end
  end

  defp dispatch_prompt(:scry, proj, _prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :cards, [])

    answer_scry_or_surveil(
      proj,
      input,
      cards,
      %{
        kind: :scry,
        question: "Scry #{length(cards)}",
        keys: {:top, :bottom},
        labels: {"Top", "Bottom"}
      },
      ctx,
      fallback
    )
  end

  defp dispatch_prompt(:surveil, proj, _prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :cards, [])

    answer_scry_or_surveil(
      proj,
      input,
      cards,
      %{
        kind: :surveil,
        question: "Surveil #{length(cards)}",
        keys: {:top, :graveyard},
        labels: {"Top", "Graveyard"}
      },
      ctx,
      fallback
    )
  end

  defp dispatch_prompt(kind, proj, prompt, opts, input, ctx, fallback)
       when kind in [:discard, :cleanup_discard, :choose_discard] do
    answer_discard(kind, proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(:choose_objects, proj, prompt, opts, input, ctx, fallback) do
    answer_choose_objects(proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(kind, proj, prompt, opts, input, ctx, fallback)
       when kind in [:pay_cost_objects, :sacrifice_objects] do
    answer_sacrifice_or_cost_objects(kind, proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(:choose_hybrid, proj, prompt, opts, input, ctx, fallback) do
    answer_choose_hybrid(proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(:order_library_cards, proj, prompt, opts, input, ctx, fallback) do
    answer_order_library_cards(proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(:order_graveyard_cards, _proj, _prompt, opts, _input, ctx, _fallback) do
    ids = opts |> Map.get(:cards, []) |> Enum.map(&card_id/1)
    {ids, nil, ctx}
  end

  defp dispatch_prompt(:choose_cards, proj, prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :cards, [])
    min_c = Map.get(opts, :min, 1)
    max_c = Map.get(opts, :max, min_c)
    desc = Map.get(opts, :description) || Map.get(prompt, :message) || "choose cards"

    answer_card_selection(
      %{
        proj: proj,
        input: input,
        kind: :choose_cards,
        qkey: "choose_card",
        question: desc,
        single_instructions: "Which card should you choose for: #{desc}?",
        score_instructions: "How strongly should you choose this card for: #{desc}?",
        verb: "Choose"
      },
      cards,
      {min_c, max_c},
      ctx,
      fallback
    )
  end

  defp dispatch_prompt(:choose_from_zone, proj, prompt, opts, input, ctx, fallback) do
    candidates = Map.get(opts, :candidates, [])
    min_c = Map.get(opts, :min, 1)
    max_c = Map.get(opts, :max, min_c)
    desc = Map.get(opts, :description) || Map.get(prompt, :message) || "choose from zone"

    answer_card_selection(
      %{
        proj: proj,
        input: input,
        kind: :choose_from_zone,
        qkey: "choose_zone",
        question: desc,
        single_instructions: "Which card should you pick for: #{desc}?",
        score_instructions: "How strongly should you pick this card for: #{desc}?",
        verb: "Choose"
      },
      candidates,
      {min_c, max_c},
      ctx,
      fallback
    )
  end

  defp dispatch_prompt(:search_library, proj, prompt, opts, input, ctx, fallback) do
    answer_search_library(proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(kind, proj, prompt, opts, input, ctx, fallback)
       when kind in [:choose_permanent, :choose_object] do
    desc = Map.get(opts, :description) || Map.get(prompt, :message) || "Choose card"

    items =
      opts
      |> Map.get(:candidates, [])
      |> ActionDedup.dedup_cards(proj)
      |> Enum.take(@max_choice_options)
      |> Enum.map(fn {c, n} ->
        {card_id(c), describe_card_with_count(c, n, proj), pretty_card(c, proj)}
      end)

    qspec = %{
      proj: proj,
      input: input,
      qkey: to_string(kind),
      kind: kind,
      question: desc,
      instructions: "Which card should you choose for: #{desc}?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:legend_rule, proj, _prompt, opts, input, ctx, fallback) do
    cands = Map.get(opts, :candidates, [])
    deduped = ActionDedup.dedup_cards(cands, proj)

    case deduped do
      [{only, _count}] ->
        {card_id(only), nil, ctx}

      many ->
        items =
          many
          |> Enum.take(@max_choice_options)
          |> Enum.map(fn {c, n} ->
            {card_id(c), "Keep " <> describe_card_with_count(c, n, proj),
             "Keep " <> pretty_legend_candidate(c, proj)}
          end)

        qspec = %{
          proj: proj,
          input: input,
          qkey: "legend",
          kind: :legend_rule,
          question: "Legend rule — keep one",
          instructions:
            "Which legendary permanent should you KEEP on the battlefield? Prefer keeping an untapped, non-summoning-sick, undamaged, or attached/equipped copy."
        }

        ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp dispatch_prompt(:choose_attach, proj, prompt, opts, input, ctx, fallback) do
    items =
      opts
      |> Map.get(:legal_targets, [])
      |> Enum.take(@max_choice_options)
      |> Enum.map(&{&1, describe_target(&1, proj), pretty_target(&1, proj)})

    qspec = %{
      proj: proj,
      input: input,
      qkey: "attach",
      kind: :choose_attach,
      question: Map.get(prompt, :message) || "Choose attachment target",
      instructions: "What permanent should this attach to?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_mana, proj, prompt, opts, input, ctx, fallback) do
    allowed = Map.get(opts, :allowed, [:W])

    if Map.get(opts, :any_combination?, false) do
      amount = Map.get(opts, :amount, 1)
      combos = mana_combinations_with_replacement(allowed, amount, 24)

      case combos do
        [only] ->
          {only, nil, ctx}

        [_ | _] = many ->
          items =
            Enum.map(many, fn combo ->
              label = format_mana_combo(combo)
              {combo, "Add #{label}", "Add #{label}"}
            end)

          qspec = %{
            proj: proj,
            input: input,
            qkey: "mana",
            kind: :choose_mana,
            question: Map.get(prompt, :message) || "Choose mana combination",
            instructions: "Which combination of #{amount} mana should you produce?"
          }

          ask_choice(qspec, items, ctx, fallback)

        :too_many ->
          items =
            Enum.map(allowed, fn c ->
              combo = List.duplicate(c, amount)
              label = format_mana_combo(combo)
              {combo, "Add #{label}", "Add #{label}"}
            end)

          qspec = %{
            proj: proj,
            input: input,
            qkey: "mana",
            kind: :choose_mana,
            question: Map.get(prompt, :message) || "Choose mana color",
            instructions: "Which mana color should you produce to cast your spells?"
          }

          ask_choice(qspec, items, ctx, fallback)
      end
    else
      items = Enum.map(allowed, &{&1, "Add {#{&1}} mana", "Add {#{&1}}"})

      qspec = %{
        proj: proj,
        input: input,
        qkey: "mana",
        kind: :choose_mana,
        question: Map.get(prompt, :message) || "Choose mana color",
        instructions: "Which mana color should you produce to cast your spells?"
      }

      ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp dispatch_prompt(:choose_player, proj, prompt, opts, input, ctx, fallback) do
    items =
      opts
      |> Map.get(:players, [])
      |> Enum.map(&{&1, describe_target({:player, &1}, proj), pretty_target({:player, &1}, proj)})

    qspec = %{
      proj: proj,
      input: input,
      qkey: "player",
      kind: :choose_player,
      question: Map.get(prompt, :message) || "Choose a player",
      instructions: "Which player should you choose for: #{Map.get(prompt, :message, "")}?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_option, proj, prompt, opts, input, ctx, fallback) do
    items =
      opts
      |> Map.get(:options, [])
      |> Enum.map(fn o ->
        lbl = if is_binary(o), do: o, else: to_string(o)
        {o, lbl, lbl}
      end)

    qspec = %{
      proj: proj,
      input: input,
      qkey: "option",
      kind: :choose_option,
      question: Map.get(prompt, :message) || "Choose an option",
      instructions: "Which option is best here?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_cast_from_exile, proj, _prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :cards, [])
    free? = Map.get(opts, :without_paying?, false)

    cast_items =
      Enum.map(cards, fn c ->
        api =
          if free?,
            do:
              "Cast #{pretty_card(c, proj)} FOR FREE (0 mana, without paying its mana cost) — #{describe_card_without_cost(c, proj)}",
            else: "Cast " <> describe_card(c, proj)

        pretty =
          if free?,
            do: "Cast #{pretty_card(c, proj)} (free)",
            else: "Cast " <> pretty_card(c, proj)

        {{:cast, card_id(c)}, api, pretty}
      end)

    decline_item =
      if free?,
        do: {:done, "Decline free cast (put exiled cards on bottom of library)", "Decline"},
        else: {:done, "Stop casting from exile", "Done"}

    items = cast_items ++ [decline_item]

    instructions =
      if free? do
        "You may cast an exiled card FOR FREE (0 mana required, without paying its mana cost — even if you are tapped out or lack its colors). " <>
          "Almost always cast a free creature, removal, or value spell unless casting it would hurt you."
      else
        "Should you cast an exiled card now or stop?"
      end

    qspec = %{
      proj: proj,
      input: input,
      qkey: "exile_cast",
      kind: :choose_cast_from_exile,
      question: if(free?, do: "Cast exiled spell for free?", else: "Cast from exile?"),
      instructions: instructions
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_replacement, proj, _prompt, opts, input, ctx, fallback) do
    items =
      opts
      |> Map.get(:candidates, [])
      |> Enum.map(fn c ->
        lbl = Map.get(c, :description) || inspect(c)
        {c.id, lbl, lbl}
      end)

    qspec = %{
      proj: proj,
      input: input,
      qkey: "replacement",
      kind: :choose_replacement,
      question: "Order replacement effect",
      instructions: "Which replacement effect should apply first?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_additional_cost, proj, _prompt, opts, input, ctx, fallback) do
    items =
      opts
      |> Map.get(:choices, [])
      |> Enum.map(fn c ->
        lbl = Map.get(c, :label) || inspect(c)
        {c.index, lbl, lbl}
      end)

    qspec = %{
      proj: proj,
      input: input,
      qkey: "add_cost",
      kind: :choose_additional_cost,
      question: "Choose additional cost",
      instructions: "Which additional cost should you pay?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_color, proj, prompt, opts, input, ctx, fallback) do
    colors = Map.get(opts, :colors, [:white, :blue, :black, :red, :green])
    items = Enum.map(colors, &{&1, color_label(&1), color_label(&1)})

    qspec = %{
      proj: proj,
      input: input,
      qkey: "color",
      kind: :choose_color,
      question: Map.get(prompt, :message) || "Choose a color",
      instructions: "Which color should you choose?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_creature_type, proj, prompt, opts, input, ctx, fallback) do
    types =
      case Map.get(opts, :types) do
        [_ | _] = list -> list
        _ -> CreatureTypes.all() |> Enum.take(20)
      end

    items = Enum.map(types, &{&1, to_string(&1), to_string(&1)})

    qspec = %{
      proj: proj,
      input: input,
      qkey: "creature_type",
      kind: :choose_creature_type,
      question: Map.get(prompt, :message) || "Choose creature type",
      instructions: "Which creature type should you choose?"
    }

    ask_choice(qspec, items, ctx, fallback)
  end

  defp dispatch_prompt(:choose_keep_per_type, proj, prompt, opts, input, ctx, fallback) do
    answer_choose_keep_per_type(proj, prompt, opts, input, ctx, fallback)
  end

  defp dispatch_prompt(
         :choose_x,
         proj,
         %{payment_bounds: %{kind: :choose_x} = bounds} = prompt,
         opts,
         input,
         ctx,
         fallback
       ) do
    answer_bounded_numeric_model(:choose_x, proj, prompt, opts, bounds, input, ctx, fallback)
  end

  defp dispatch_prompt(:choose_x, proj, prompt, opts, input, ctx, fallback) do
    min_x = Map.get(opts, :min, 0)
    avail = ActionDedup.estimated_available_mana(proj, proj.viewer_id)
    {est_max, cost_note} = affordable_x_bounds(proj, opts, min_x, avail)

    cap =
      case Map.get(opts, :max) do
        m when is_integer(m) -> min(m, est_max)
        _ -> est_max
      end

    max_x = max(min_x, min(cap, min_x + 12))

    if max_x == min_x and Map.get(opts, :max) == min_x do
      {min_x, nil, ctx}
    else
      upper = if max_x == min_x, do: min_x + 1, else: max_x
      items = Enum.map(min_x..upper, &{&1, "X = #{&1}", "X = #{&1}"})

      qspec = %{
        proj: proj,
        input: input,
        qkey: "x_val",
        kind: :choose_x,
        question: Map.get(prompt, :message) || "Choose value for X",
        instructions:
          "What value of X should you choose? Projection estimate is ~#{avail} mana#{cost_note} (estimate only, menu capped at #{upper} — not an engine-verified maximum)."
      }

      ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp dispatch_prompt(
         :choose_squad,
         proj,
         %{payment_bounds: %{kind: :choose_squad} = bounds} = prompt,
         opts,
         input,
         ctx,
         fallback
       ) do
    answer_bounded_numeric_model(:choose_squad, proj, prompt, opts, bounds, input, ctx, fallback)
  end

  defp dispatch_prompt(:choose_squad, proj, prompt, opts, input, ctx, fallback) do
    min_s = Map.get(opts, :min, 0) || 0
    est_max = estimate_squad_max(proj, opts, min_s)
    hard_max = Map.get(opts, :max)

    upper =
      case hard_max do
        m when is_integer(m) -> max(min_s, min(m, min(est_max, min_s + 8)))
        _ -> max(min_s + 1, min(est_max, min_s + 8))
      end

    if upper == min_s and hard_max == min_s do
      {min_s, nil, ctx}
    else
      items =
        Enum.map(min_s..upper, fn n ->
          lbl = format_squad_label(n, false)
          {n, lbl, lbl}
        end)

      qspec = %{
        proj: proj,
        input: input,
        qkey: "squad",
        kind: :choose_squad,
        question: Map.get(prompt, :message) || "Choose squad count",
        instructions:
          "Choose how many times to pay the squad cost (projection estimate only; menu capped at #{upper} — not an engine-verified maximum)."
      }

      ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp dispatch_prompt(:order_triggers, proj, _prompt, opts, input, ctx, fallback) do
    answer_order_triggers(proj, input, opts, ctx, fallback)
  end

  defp dispatch_prompt(:divide_among_targets, proj, prompt, opts, input, ctx, fallback) do
    answer_divide_among_targets(proj, prompt, input, opts, ctx, fallback)
  end

  defp dispatch_prompt(:assign_combat_damage, proj, _prompt, opts, input, ctx, fallback) do
    answer_assign_combat_damage(proj, input, opts, ctx, fallback)
  end

  defp dispatch_prompt(kind, proj, prompt, _opts, _input, ctx, fallback) do
    desc = Map.get(prompt, :message) || format_kind(kind)
    fallback_with_trace(proj, kind, desc, ctx, fallback)
  end

  defp dispatch_fixed_optional_cost(proj, prompt, opts, input, ctx, fallback) do
    bounds = Map.get(prompt, :payment_bounds)

    if is_map(bounds) and bounds[:definitely_unpayable?] == true do
      {false, nil, ctx}
    else
      cost = Map.get(opts, :cost_text, "optional cost")
      pay_lbl = format_pay_label(cost)
      msg = Map.get(prompt, :message) || "#{pay_lbl}?"
      tactical? = Map.get(ctx, :tactical_hints?, true)
      bounds_note = optional_cost_bounds_note(bounds)

      case if(tactical?, do: check_optional_cost_context(proj, cost), else: {:ask, ""}) do
        {:shockland_choice, mode, note} ->
          {pay_api, decline_api} =
            case mode do
              :decline ->
                {"#{pay_lbl} (enter UNTAPPED — CAUTION: #{note})",
                 "Decline (enter TAPPED — SAVE 2 LIFE! [RECOMMENDED — no spell in hand needs this mana])"}

              :pay ->
                {"#{pay_lbl} (enter UNTAPPED — #{note})",
                 "Decline (enter TAPPED — saves 2 life, delays mana by 1 turn)"}

              :neutral ->
                {"#{pay_lbl} (enter UNTAPPED so you can use this mana right now)",
                 "Decline (enter TAPPED — save 2 life)"}
            end

          items = [{true, pay_api, pay_lbl}, {false, decline_api, "Decline"}]

          qspec = %{
            proj: proj,
            input: input,
            qkey: "pay_opt",
            kind: :pay_optional_cost,
            question: "#{pay_lbl}?",
            instructions:
              "As #{proj.viewer_id}, should you pay 2 life for #{msg} to enter untapped, or decline to enter tapped and save 2 life?#{bounds_note}"
          }

          ask_choice(qspec, items, ctx, fallback)

        {:ask, extra_ctx} ->
          pay_label =
            if is_map(bounds) and bounds[:has_unknown?] == true,
              do: "#{pay_lbl} (payment unverified)",
              else: pay_lbl

          qspec = %{
            proj: proj,
            input: input,
            qkey: "pay_opt",
            kind: :pay_optional_cost,
            question: "#{pay_lbl}?",
            instructions:
              "As #{proj.viewer_id}, should you #{String.downcase(pay_lbl)}? Context: #{msg}.#{extra_ctx}#{bounds_note} " <>
                "Pay 2 life for a shockland when untapped mana lets you cast a spell on curve; pay mana tax (like Mana Leak/Force Spike) to keep an important spell from being countered.",
            labels: {pay_label, "Decline"}
          }

          ask_noul(qspec, ctx, fallback)
      end
    end
  end

  defp mana_combinations_with_replacement([], _n, _limit), do: []

  defp mana_combinations_with_replacement(_allowed, n, _limit) when not is_integer(n) or n <= 0,
    do: [[]]

  defp mana_combinations_with_replacement(allowed, n, limit) do
    m = length(allowed)

    if combinations_with_replacement_count(m, n) > limit do
      :too_many
    else
      do_combos_with_replacement(allowed, n)
    end
  end

  defp format_mana_combo(colors) when is_list(colors) do
    Enum.map_join(colors, "", &"{#{&1}}")
  end

  # --- Specialized Prompt Handlers ---

  defp strictly_upside_may?(desc) when is_binary(desc) do
    down = String.downcase(desc)

    has_cost? =
      Regex.match?(~r/\b(pay|discard|sacrifice|exile|tap|remove|return|mill)\b/, down)

    not has_cost? and
      (Regex.match?(~r/you may untap (?!target|an opponent|each)/, down) or
         Regex.match?(~r/you may gain \d+ life/, down) or
         Regex.match?(~r/you may have (?:target |each )?opponent lose \d+ life/, down))
  end

  defp strictly_upside_may?(_), do: false

  defp check_buyback_affordability(proj, cost_text) when is_binary(cost_text) do
    trimmed = String.trim(cost_text)
    down = String.downcase(trimmed)

    cond do
      Regex.match?(~r/^(\{[^}]+\})+$/, trimmed) ->
        case check_kicker_affordability(proj, trimmed) do
          {:unaffordable, avail, needed} ->
            {:unaffordable, {:mana, avail, needed}}

          {:affordable, avail, needed} ->
            {:affordable,
             " (You have #{avail} mana available; casting with buyback costs #{needed} total mana.)"}

          :unknown ->
            :unknown
        end

      String.contains?(down, "discard") ->
        req =
          cond do
            String.contains?(down, "three") or String.contains?(down, "3") -> 3
            String.contains?(down, "two") or String.contains?(down, "2") -> 2
            String.contains?(down, "a card") or String.contains?(down, "1") -> 1
            true -> nil
          end

        case {req, Map.get(proj, :stack, [])} do
          {n, [_ | _]} when is_integer(n) ->
            hand_n = length(get_in(proj, [:players, proj.viewer_id, :hand]) || [])

            if hand_n < n,
              do: {:unaffordable, {:discard, hand_n, n}},
              else:
                {:affordable,
                 " (You have #{hand_n} card#{plural(hand_n)} left in hand; paying buyback discards #{n} of them.)"}

          _ ->
            :unknown
        end

      true ->
        :unknown
    end
  end

  defp check_buyback_affordability(_proj, _cost_text), do: :unknown

  defp check_optional_cost_context(proj, cost_text) when is_binary(cost_text) do
    trimmed = String.trim(cost_text)
    down = String.downcase(trimmed)

    cond do
      Regex.match?(~r/^(\{[^}]+\})+$/, trimmed) ->
        avail = ActionDedup.estimated_available_mana(proj, proj.viewer_id)
        {:ask, optional_cost_stack_hint(proj, trimmed, avail)}

      String.contains?(down, "2 life") ->
        shockland_curve_decision(proj)

      true ->
        {:ask, ""}
    end
  end

  defp check_optional_cost_context(_proj, _cost_text), do: {:ask, ""}

  defp conservative_unknown_values([], _reachable, _est_max, _min_val), do: []

  defp conservative_unknown_values(unknown_values, reachable_values, est_max, min_val) do
    next_after_proven =
      case List.last(reachable_values) do
        n when is_integer(n) -> n + 1
        _ -> min_val
      end

    cap = max(est_max || min_val, next_after_proven)

    case Enum.filter(unknown_values, &(&1 <= cap)) do
      [] -> Enum.take(unknown_values, 1)
      selected -> selected
    end
  end

  defp estimate_squad_max(proj, opts, min_s) do
    avail = ActionDedup.estimated_available_mana(proj, proj.viewer_id)
    base_mv = Map.get(opts, :base_mana_value, 0) || 0

    squad_mv =
      case Map.get(opts, :squad_cost) do
        mc when is_map(mc) -> Preme.ManaCost.mana_value(mc)
        _ -> 1
      end

    max(min_s, div(max(avail - base_mv, 0), max(squad_mv, 1)))
  end

  defp format_squad_label(0, false), do: "Squad = 0 (no extra copies)"
  defp format_squad_label(0, true), do: "Squad = 0 (unverified)"
  defp format_squad_label(1, false), do: "Squad = 1 (+1 copy)"
  defp format_squad_label(1, true), do: "Squad = 1 (+1 copy, unverified)"
  defp format_squad_label(n, false), do: "Squad = #{n} (+#{n} copies)"
  defp format_squad_label(n, true), do: "Squad = #{n} (+#{n} copies, unverified)"

  defp numeric_choice_plan(kind, proj, prompt, bounds) when kind in [:choose_x, :choose_squad] do
    opts = Map.get(prompt, :options) || %{}
    prompt_min = Map.get(bounds, :prompt_min, Map.get(bounds, :min, 0)) || 0
    win_min = Map.get(bounds, :window_min, prompt_min) || prompt_min
    avail = ActionDedup.estimated_available_mana(proj, proj.viewer_id)

    est_max =
      case kind do
        :choose_x -> elem(affordable_x_bounds(proj, opts, win_min, avail), 0)
        :choose_squad -> estimate_squad_max(proj, opts, win_min)
      end

    reachable = Map.get(bounds, :reachable_values, [])
    unknown_all = Map.get(bounds, :unknown_values, [])
    unknown_offered = conservative_unknown_values(unknown_all, reachable, est_max, win_min)

    offered =
      (Enum.map(reachable, &{&1, :reachable}) ++ Enum.map(unknown_offered, &{&1, :unknown}))
      |> Enum.sort_by(&elem(&1, 0))

    items = Enum.map(offered, &format_numeric_item(kind, &1))
    qkey = if kind == :choose_squad, do: "squad", else: "x_val"
    tag = if kind == :choose_squad, do: "Squad", else: "X"

    question =
      Map.get(prompt, :message) ||
        if(kind == :choose_squad, do: "Choose squad count", else: "Choose value for X")

    proven_unique? = Map.get(bounds, :proven_unique?, false) == true

    outcome =
      case PaymentBounds.forced_answer(prompt) do
        {:ok, forced} ->
          {:forced, forced}

        :none ->
          case offered do
            [] ->
              {action, label, reason} =
                empty_numeric_fallback(proj, prompt, bounds, kind, tag, prompt_min)

              {:empty, action, label, reason}

            [{only_val, status}] when not proven_unique? ->
              {_val, _api, pretty} = hd(items)
              reason = incomplete_singleton_reason(tag, bounds, only_val, status)
              {:incomplete_singleton, only_val, pretty, reason}

            [{only_val, _status}] ->
              {:forced, only_val}

            _ ->
              {:choose, items}
          end
      end

    %{
      kind: kind,
      qkey: qkey,
      tag: tag,
      question: question,
      avail: avail,
      prompt_min: prompt_min,
      window_min: win_min,
      reachable: reachable,
      unknown_offered: unknown_offered,
      offered: offered,
      items: items,
      outcome: outcome
    }
  end

  defp answer_bounded_numeric_model(kind, proj, prompt, opts, bounds, input, ctx, fallback) do
    plan = numeric_choice_plan(kind, proj, prompt, bounds)

    case plan.outcome do
      {:forced, val} ->
        {val, nil, ctx}

      {:empty, action, label, reason} ->
        limited_search_fallback_trace(
          proj,
          kind,
          plan.qkey,
          plan.question,
          action,
          label,
          reason,
          ctx
        )

      {:incomplete_singleton, only_val, pretty, reason} ->
        limited_search_fallback_trace(
          proj,
          kind,
          plan.qkey,
          plan.question,
          only_val,
          pretty,
          reason,
          ctx
        )

      {:choose, items} ->
        instructions =
          case kind do
            :choose_x ->
              exact_cap = Map.get(bounds, :exact_max) || Map.get(bounds, :max_proven_value)

              x_counter_hint =
                if Map.get(ctx, :tactical_hints?, true) and Map.get(bounds, :exact_max?, false) and
                     is_integer(exact_cap),
                   do: soft_x_counter_hint(proj, opts, exact_cap),
                   else: ""

              choose_x_bounds_instructions(bounds, plan.unknown_offered, plan.avail) <>
                x_counter_hint

            :choose_squad ->
              choose_squad_bounds_instructions(bounds, plan.unknown_offered, opts)
          end

        qspec = %{
          proj: proj,
          input: input,
          qkey: plan.qkey,
          kind: kind,
          question: plan.question,
          instructions: instructions
        }

        ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp answer_bounded_numeric_heuristic(kind, proj, prompt, bounds, ctx) do
    plan = numeric_choice_plan(kind, proj, prompt, bounds)

    case plan.outcome do
      {:forced, val} ->
        {val, nil, ctx}

      {:empty, action, label, reason} ->
        limited_search_fallback_trace(
          proj,
          kind,
          plan.qkey,
          plan.question,
          action,
          label,
          reason,
          ctx
        )

      {:incomplete_singleton, only_val, pretty, reason} ->
        limited_search_fallback_trace(
          proj,
          kind,
          plan.qkey,
          plan.question,
          only_val,
          pretty,
          reason,
          ctx
        )

      {:choose, items} ->
        pref = raw_heuristic_preference(proj, prompt)

        if plan.reachable != [] do
          chosen = select_by_heuristic_pref(plan.reachable, pref)

          trace =
            build_heuristic_choice_trace(proj, kind, plan.question, items, chosen, ctx)
            |> Map.put(:question_key, plan.qkey)

          {chosen, trace, ctx}
        else
          chosen = select_by_heuristic_pref(plan.unknown_offered, pref)
          reasons = Enum.map_join(Map.get(bounds, :unknown_reasons, []), ", ", &inspect/1)
          label = format_unverified_numeric_label(kind, chosen)

          reason =
            "limited_search_unverified_only: no verified #{plan.tag} value in #{bounds_window_text(bounds)}; choosing unverified #{label} (#{reasons})"

          ctx2 = bump_fallback(ctx)

          trace =
            build_heuristic_choice_trace(proj, kind, plan.question, items, chosen, ctx2)
            |> Map.put(:question_key, plan.qkey)
            |> Map.put(:fallback?, true)
            |> Map.put(:fallback_reason, reason)

          {chosen, trace, ctx2}
        end
    end
  end

  # Shared bounded heuristic selection used by primary :heuristic, scorer-failure
  # fallback, and Recorder retries:
  #   1. Preserve legal heuristic preference when verified reachable.
  #   2. Otherwise choose the closest verified reachable alternative, breaking
  #      exact-distance ties in favor of the higher integer ({abs(v - pref), -v}).
  #   3. When no verified reachable value exists, fall back to unverified offered
  #      values using the same tie rule, or legal cancellation / bounded fallback.
  defp bounded_heuristic_fallback_answer(kind, proj, prompt, bounds) do
    plan = numeric_choice_plan(kind, proj, prompt, bounds)

    case plan.outcome do
      {:forced, val} ->
        val

      {:empty, action, _label, _reason} ->
        action

      {:incomplete_singleton, only_val, _pretty, _reason} ->
        only_val

      {:choose, _items} ->
        pref = raw_heuristic_preference(proj, prompt)

        cond do
          plan.reachable != [] -> select_by_heuristic_pref(plan.reachable, pref)
          plan.unknown_offered != [] -> select_by_heuristic_pref(plan.unknown_offered, pref)
          Map.get(prompt, :cancellable?, false) -> :cancel
          true -> plan.prompt_min
        end
    end
  end

  defp raw_heuristic_preference(proj, prompt) do
    {pref, _} = Heuristic.answer_prompt(proj, prompt, [], %{})
    pref
  end

  defp select_by_heuristic_pref(values, pref) when is_list(values) and is_integer(pref) do
    if pref in values do
      pref
    else
      Enum.min_by(values, fn v -> {abs(v - pref), -v} end)
    end
  end

  defp select_by_heuristic_pref([first | _], _pref), do: first

  defp rank_numeric_values(values, pref) when is_list(values) and is_integer(pref) do
    Enum.sort_by(values, fn v -> {abs(v - pref), -v} end)
  end

  defp rank_numeric_values(values, _pref) when is_list(values), do: values

  defp format_numeric_item(:choose_x, {x, :reachable}), do: {x, "X = #{x}", "X = #{x}"}

  defp format_numeric_item(:choose_x, {x, :unknown}),
    do: {x, "X = #{x} (unverified)", "X = #{x} (unverified)"}

  defp format_numeric_item(:choose_squad, {n, :reachable}) do
    lbl = format_squad_label(n, false)
    {n, lbl, lbl}
  end

  defp format_numeric_item(:choose_squad, {n, :unknown}) do
    lbl = format_squad_label(n, true)
    {n, lbl, lbl}
  end

  defp format_unverified_numeric_label(:choose_x, n), do: "X = #{n} (unverified)"
  defp format_unverified_numeric_label(:choose_squad, n), do: format_squad_label(n, true)

  defp bounds_window_text(bounds) do
    lo =
      Map.get(bounds, :examined_min) || Map.get(bounds, :window_min) || Map.get(bounds, :min, 0)

    hi = Map.get(bounds, :examined_max) || Map.get(bounds, :probed_max)
    if is_integer(hi), do: "#{lo}..#{hi}", else: "empty window (min #{lo})"
  end

  defp choose_x_bounds_instructions(bounds, unknown_offered, avail) do
    window_str = bounds_window_text(bounds)

    proven_part =
      case bounds.reachable_values do
        [] -> "No X value was engine-verified reachable in #{window_str}."
        vals -> "Engine-verified reachable X values: #{Enum.join(vals, ", ")}."
      end

    unknown_part =
      if Map.get(bounds, :has_unknown?, false) do
        reasons = Enum.map_join(Map.get(bounds, :unknown_reasons, []), ", ", &inspect/1)
        offered_str = Enum.join(unknown_offered, ", ")

        " Unverified conservative options (#{offered_str}) could not be proved reachable or unreachable (#{reasons}); do not assume an exact maximum."
      else
        ""
      end

    below_part =
      if Map.get(bounds, :unexamined_below?, false) do
        " Values below #{Map.get(bounds, :window_min)} (down to prompt min #{Map.get(bounds, :prompt_min)}) were not examined."
      else
        ""
      end

    exact_max = Map.get(bounds, :exact_max) || Map.get(bounds, :max_proven_value)

    cap_part =
      cond do
        Map.get(bounds, :exact_max?, false) and is_integer(exact_max) ->
          " Exact maximum X is #{exact_max}."

        Map.get(bounds, :budget_exhausted?, false) ->
          " Search budget exhausted in #{window_str}; higher values remain unexamined, so no exact maximum is claimed."

        Map.get(bounds, :truncated?, false) ->
          ub_note =
            if is_integer(Map.get(bounds, :upper_bound)),
              do: "engine upper bound is #{bounds.upper_bound}",
              else: "higher values exist or remain unexamined"

          " Menu truncated at limit #{bounds.menu_limit} (probed #{window_str}; #{ub_note}, so no exact maximum is claimed)."

        Map.get(bounds, :unexamined_above?, false) ->
          " Probed window #{window_str} (menu limit #{bounds.menu_limit}); higher values were not exhaustively proved unreachable (estimate ~#{avail} mana)."

        true ->
          ""
      end

    "What value of X should you choose? #{proven_part}#{unknown_part}#{below_part}#{cap_part}"
  end

  defp choose_squad_bounds_instructions(bounds, unknown_offered, _opts) do
    window_str = bounds_window_text(bounds)

    proven_part =
      case bounds.reachable_values do
        [] ->
          "No squad count was engine-verified reachable in #{window_str}."

        vals ->
          "Engine-verified reachable squad counts: #{Enum.join(vals, ", ")}."
      end

    unknown_part =
      if Map.get(bounds, :has_unknown?, false) do
        reasons = Enum.map_join(Map.get(bounds, :unknown_reasons, []), ", ", &inspect/1)
        offered_str = Enum.join(unknown_offered, ", ")

        " Unverified conservative options (#{offered_str}) could not be proved reachable or unreachable (#{reasons}); do not assume an exact maximum."
      else
        ""
      end

    below_part =
      if Map.get(bounds, :unexamined_below?, false) do
        " Counts below #{Map.get(bounds, :window_min)} (down to prompt min #{Map.get(bounds, :prompt_min)}) were not examined."
      else
        ""
      end

    exact_max = Map.get(bounds, :exact_max) || Map.get(bounds, :max_proven_value)

    cap_part =
      cond do
        Map.get(bounds, :exact_max?, false) and is_integer(exact_max) ->
          " Exact maximum squad count is #{exact_max}."

        Map.get(bounds, :budget_exhausted?, false) ->
          " Search budget exhausted in #{window_str}; higher counts remain unexamined."

        Map.get(bounds, :truncated?, false) ->
          " Menu truncated at limit #{bounds.menu_limit} (probed #{window_str}; higher counts remain unexamined)."

        Map.get(bounds, :unexamined_above?, false) ->
          " Probed window #{window_str} (menu limit #{bounds.menu_limit}); higher counts were not exhaustively proved unreachable."

        true ->
          ""
      end

    "Choose how many times to pay the squad cost. #{proven_part}#{unknown_part}#{below_part}#{cap_part}"
  end

  # --- Optional-Amount ({X}) Planning & Attribution ---

  @valid_optional_x_policies [:auto, :lands_only, :all_sources]

  defp optional_x_plan(proj, prompt, spec, %{kind: :pay_optional_x} = bounds, ctx) do
    decline_val = Map.get(spec, :default_decline, false)
    permitted_policy = Map.get(ctx, :optional_x_sources, :auto)
    question = Map.get(prompt, :message) || "Pay X?"
    avail = ActionDedup.estimated_available_mana(proj, proj.viewer_id)
    attempt_action = Map.get(spec, :attempt_action)
    window_min = Map.get(bounds, :window_min, Map.get(bounds, :min, 0)) || 0
    out_of_window? = Map.get(bounds, :out_of_window?, false) == true
    excluded_oid = Map.get(bounds, :manland_exclude_oid)

    base_meta = %{
      permitted_policy: permitted_policy,
      manland_exclude_oid: excluded_oid,
      verified_values: [],
      unknown_values: [],
      excluded_values: Map.get(bounds, :manual_only_values, []),
      out_of_window?: out_of_window?
    }

    cond do
      permitted_policy not in @valid_optional_x_policies ->
        reason =
          "invalid_optional_x_source_policy: #{inspect(permitted_policy)} is not supported (expected :auto, :lands_only, or :all_sources)"

        %{
          question: question,
          decline_val: decline_val,
          meta: base_meta,
          outcome:
            {:policy_decline, decline_val, "Decline payment (invalid source policy)", reason}
        }

      not is_nil(Map.get(bounds, :error)) ->
        reason = "optional_x_bounds_error: #{inspect(bounds.error)}"

        %{
          question: question,
          decline_val: decline_val,
          meta: base_meta,
          outcome: {:policy_decline, decline_val, "Decline payment (bounds query error)", reason}
        }

      match?({:ok, _}, PaymentBounds.forced_answer(prompt)) ->
        {:ok, forced} = PaymentBounds.forced_answer(prompt)

        %{
          question: question,
          decline_val: decline_val,
          meta: base_meta,
          outcome: {:forced, forced}
        }

      permitted_policy == :lands_only and is_nil(Map.get(bounds, :lands_only_verdicts)) ->
        reason =
          "optional_x_policy_unprobed: :lands_only feasibility was not probed; refusing to widen to :auto or :all_sources"

        %{
          question: question,
          decline_val: decline_val,
          meta: base_meta,
          outcome:
            {:policy_decline, decline_val, "Decline payment (:lands_only bounds unavailable)",
             reason}
        }

      true ->
        {verified_entries, unknown_entries, excluded_vals, excluded_unknown_vals} =
          select_optional_x_entries(bounds, permitted_policy, avail, window_min)

        offered_entries = Enum.sort_by(verified_entries ++ unknown_entries, &elem(&1, 0))
        verified_vals = Enum.map(verified_entries, &elem(&1, 0)) |> Enum.sort()
        unknown_vals = Enum.map(unknown_entries, &elem(&1, 0)) |> Enum.sort()

        meta = %{
          permitted_policy: permitted_policy,
          manland_exclude_oid: excluded_oid,
          verified_values: verified_vals,
          unknown_values: unknown_vals,
          excluded_values: excluded_vals,
          out_of_window?: out_of_window?
        }

        if offered_entries == [] do
          reason =
            optional_x_policy_decline_reason(
              bounds,
              permitted_policy,
              excluded_vals,
              excluded_unknown_vals
            )

          %{
            question: question,
            decline_val: decline_val,
            meta: meta,
            outcome:
              {:policy_decline, decline_val,
               "Decline payment (limited search / #{inspect(permitted_policy)} policy)", reason}
          }
        else
          payments =
            Enum.map(offered_entries, &format_optional_x_item(&1, attempt_action))

          items = payments ++ [{decline_val, "Decline payment", "Decline payment"}]

          %{
            question: question,
            decline_val: decline_val,
            meta: meta,
            verified_entries: verified_entries,
            unknown_entries: unknown_entries,
            excluded_vals: excluded_vals,
            avail: avail,
            outcome: {:choose, items}
          }
        end
    end
  end

  defp optional_x_plan(proj, prompt, spec, _unenriched_bounds, ctx) do
    decline_val = Map.get(spec, :default_decline, false)
    permitted_policy = Map.get(ctx, :optional_x_sources, :auto)
    question = Map.get(prompt, :message) || "Pay X?"
    avail = ActionDedup.estimated_available_mana(proj, proj.viewer_id)
    attempt_action = Map.get(spec, :attempt_action)
    raw_min = Map.get(spec, :min, 0) || 0
    zero_distinct? = Map.get(spec, :zero_distinct_from_decline?, true) == true
    min_x = if raw_min == 0 and not zero_distinct?, do: 1, else: raw_min
    hard_max = Map.get(spec, :max)
    mana_cost = Map.get(spec, :mana_cost) || %{X: 1}
    fixed_zero_mv = ManaCost.mana_value(ManaCost.substitute_x(mana_cost, 0))
    non_mana_payable? = Map.get(spec, :non_mana_payable?, true) != false

    base_meta = %{
      permitted_policy: permitted_policy,
      manland_exclude_oid: nil,
      verified_values: [],
      unknown_values: [],
      excluded_values: [],
      out_of_window?: true
    }

    cond do
      permitted_policy not in @valid_optional_x_policies ->
        reason =
          "invalid_optional_x_source_policy: #{inspect(permitted_policy)} is not supported (expected :auto, :lands_only, or :all_sources)"

        %{
          question: question,
          decline_val: decline_val,
          meta: base_meta,
          outcome:
            {:policy_decline, decline_val, "Decline payment (invalid source policy)", reason}
        }

      not non_mana_payable? ->
        reason =
          "unenriched_non_mana_unpayable: projected optional_amount reports non_mana_payable?: false"

        %{
          question: question,
          decline_val: decline_val,
          meta: base_meta,
          outcome:
            {:policy_decline, decline_val, "Decline payment (non-mana cost unpayable)", reason}
        }

      true ->
        est_max_x =
          if avail < fixed_zero_mv do
            min_x - 1
          else
            upper = avail - fixed_zero_mv

            case hard_max do
              m when is_integer(m) -> min(m, min(upper, min_x + 12))
              _ -> min(upper, min_x + 12)
            end
          end

        values =
          if est_max_x >= min_x,
            do: Enum.to_list(min_x..est_max_x),
            else: []

        meta = %{base_meta | unknown_values: values}

        if values == [] do
          reason =
            "unenriched_estimate_no_payable_x: projection estimate (~#{avail} mana) cannot cover fixed cost #{fixed_zero_mv} at min X=#{min_x}; unenriched prompt cannot prove impossibility"

          %{
            question: question,
            decline_val: decline_val,
            meta: meta,
            outcome:
              {:policy_decline, decline_val, "Decline payment (unenriched estimate)", reason}
          }
        else
          payments =
            Enum.map(values, fn x ->
              eff_policy =
                if x == 0 and fixed_zero_mv == 0 and permitted_policy == :all_sources,
                  do: :auto,
                  else: permitted_policy

              format_optional_x_item({x, eff_policy, :verified}, attempt_action)
            end)

          items = payments ++ [{decline_val, "Decline payment", "Decline payment"}]

          %{
            question: question,
            decline_val: decline_val,
            meta: meta,
            avail: avail,
            max_x: est_max_x,
            outcome: {:choose, items}
          }
        end
    end
  end

  defp select_optional_x_entries(bounds, :auto, avail, window_min) do
    verified = Enum.map(bounds.auto_reachable_values, &{&1, :auto, :verified})

    unk_vals =
      conservative_unknown_values(
        bounds.auto_unknown_values,
        bounds.auto_reachable_values,
        avail,
        window_min
      )

    unknown = Enum.map(unk_vals, &{&1, :auto, :unknown})
    excluded = bounds.manual_only_values

    excluded_unk =
      (bounds.all_unknown_values -- bounds.auto_reachable_values) -- bounds.auto_unknown_values

    {verified, unknown, excluded, excluded_unk}
  end

  defp select_optional_x_entries(bounds, :lands_only, avail, window_min) do
    lo_reach = bounds.lands_only_reachable_values || []
    lo_unk = bounds.lands_only_unknown_values || []
    verified = Enum.map(lo_reach, &{&1, :lands_only, :verified})
    unk_vals = conservative_unknown_values(lo_unk, lo_reach, avail, window_min)
    unknown = Enum.map(unk_vals, &{&1, :lands_only, :unknown})
    excluded = bounds.all_reachable_values -- lo_reach
    excluded_unk = (bounds.all_unknown_values -- lo_reach) -- lo_unk
    {verified, unknown, excluded, excluded_unk}
  end

  defp select_optional_x_entries(bounds, :all_sources, avail, window_min) do
    safe_verified = Enum.map(bounds.auto_reachable_values, &{&1, :auto, :verified})
    opt_in_verified = Enum.map(bounds.manual_only_values, &{&1, :all_sources, :verified})
    verified = Enum.sort_by(safe_verified ++ opt_in_verified, &elem(&1, 0))
    all_verified_vals = Enum.map(verified, &elem(&1, 0))

    auto_unk_rem = bounds.auto_unknown_values -- all_verified_vals
    all_unk_only = (bounds.all_unknown_values -- all_verified_vals) -- auto_unk_rem
    unk_pool = Enum.sort(auto_unk_rem ++ all_unk_only)

    unk_vals =
      conservative_unknown_values(unk_pool, all_verified_vals, avail, window_min)

    unknown =
      Enum.map(unk_vals, fn x ->
        if x in auto_unk_rem, do: {x, :auto, :unknown}, else: {x, :all_sources, :unknown}
      end)

    {verified, unknown, [], []}
  end

  defp build_optional_x_action(x, policy, :auto_pay_optional_x),
    do: {:auto_pay_optional_x, x, policy}

  defp build_optional_x_action(x, :all_sources, _attempt_action),
    do: {:auto_pay_optional_x, x, :all_sources}

  defp build_optional_x_action(x, policy, _attempt_action),
    do: {:auto_pay_x, x, policy}

  defp format_optional_x_item({x, :auto, :verified}, attempt_action) do
    {build_optional_x_action(x, :auto, attempt_action), "Pay X = #{x}", "Pay X = #{x}"}
  end

  defp format_optional_x_item({x, :lands_only, :verified}, attempt_action) do
    lbl = "Pay X = #{x} (lands only)"
    {build_optional_x_action(x, :lands_only, attempt_action), lbl, lbl}
  end

  defp format_optional_x_item({x, :all_sources, :verified}, attempt_action) do
    lbl = "Pay X = #{x} (all sources / side effects)"
    {build_optional_x_action(x, :all_sources, attempt_action), lbl, lbl}
  end

  defp format_optional_x_item({x, :auto, :unknown}, attempt_action) do
    lbl = "Pay X = #{x} (unverified)"
    {build_optional_x_action(x, :auto, attempt_action), lbl, lbl}
  end

  defp format_optional_x_item({x, :lands_only, :unknown}, attempt_action) do
    lbl = "Pay X = #{x} (unverified, lands only)"
    {build_optional_x_action(x, :lands_only, attempt_action), lbl, lbl}
  end

  defp format_optional_x_item({x, :all_sources, :unknown}, attempt_action) do
    lbl = "Pay X = #{x} (unverified, all sources)"
    {build_optional_x_action(x, :all_sources, attempt_action), lbl, lbl}
  end

  defp optional_x_policy_decline_reason(bounds, policy, excluded_vals, excluded_unknown_vals) do
    cond do
      excluded_vals != [] ->
        "limited_search_auto_policy_unavailable: no X verified under #{inspect(policy)}; excluded :all_sources values #{inspect(excluded_vals)} require explicit opt-in"

      excluded_unknown_vals != [] or bounds.all_has_unknown? ->
        reasons = Enum.map_join(bounds.unknown_reasons, ", ", &inspect/1)

        "limited_search_auto_policy_unavailable: no X verified under #{inspect(policy)}; unresolved :all_sources values remain (#{reasons})"

      true ->
        "limited_search_incomplete_window: probed #{bounds.window_min}..#{bounds.probed_max} found no executable #{inspect(policy)} X value; out-of-window values remain"
    end
  end

  defp answer_bounded_optional_x_model(proj, prompt, spec, bounds, input, ctx, fallback) do
    plan = optional_x_plan(proj, prompt, spec, bounds, ctx)

    case plan.outcome do
      {:forced, val} ->
        {val, nil, ctx}

      {:policy_decline, ans, label, reason} ->
        {ans, trace, ctx2} =
          limited_search_fallback_trace(
            proj,
            :pay_optional_cost,
            "optional_x",
            plan.question,
            ans,
            label,
            reason,
            ctx
          )

        {ans, annotate_optional_x_trace(trace, ans, plan.meta), ctx2}

      {:choose, items} ->
        qspec = %{
          proj: proj,
          input: input,
          qkey: "optional_x",
          kind: :pay_optional_cost,
          question: plan.question,
          instructions: optional_x_bounds_instructions(bounds, plan)
        }

        {ans, trace, ctx2} = ask_choice(qspec, items, ctx, fallback)
        {ans, annotate_optional_x_trace(trace, ans, plan.meta), ctx2}
    end
  end

  defp answer_unenriched_optional_x_model(proj, prompt, spec, input, ctx, fallback) do
    plan = optional_x_plan(proj, prompt, spec, nil, ctx)

    case plan.outcome do
      {:policy_decline, ans, label, reason} ->
        {ans, trace, ctx2} =
          limited_search_fallback_trace(
            proj,
            :pay_optional_cost,
            "optional_x",
            plan.question,
            ans,
            label,
            reason,
            ctx
          )

        {ans, annotate_optional_x_trace(trace, ans, plan.meta), ctx2}

      {:choose, items} ->
        policy_note =
          if plan.meta.permitted_policy == :all_sources,
            do: " Source policy: :all_sources (explicit opt-in).",
            else: " Source policy: #{inspect(plan.meta.permitted_policy)}."

        qspec = %{
          proj: proj,
          input: input,
          qkey: "optional_x",
          kind: :pay_optional_cost,
          question: plan.question,
          instructions:
            "Choose how much X to pay or decline payment (projection estimate: ~#{plan.avail} mana; menu capped at X = #{plan.max_x}, estimate only — not an engine-verified maximum).#{policy_note}"
        }

        {ans, trace, ctx2} = ask_choice(qspec, items, ctx, fallback)
        {ans, annotate_optional_x_trace(trace, ans, plan.meta), ctx2}
    end
  end

  defp answer_optional_x_heuristic(proj, prompt, spec, ctx) do
    plan = optional_x_plan(proj, prompt, spec, Map.get(prompt, :payment_bounds), ctx)

    case plan.outcome do
      {:forced, val} ->
        {val, nil, ctx}

      {:policy_decline, ans, label, reason} ->
        {ans, trace, ctx2} =
          limited_search_fallback_trace(
            proj,
            :pay_optional_cost,
            "optional_x",
            plan.question,
            ans,
            label,
            reason,
            ctx
          )

        {ans, annotate_optional_x_trace(trace, ans, plan.meta), ctx2}

      {:choose, items} ->
        chosen = plan.decline_val

        trace =
          build_heuristic_choice_trace(
            proj,
            :pay_optional_cost,
            plan.question,
            items,
            chosen,
            ctx
          )
          |> Map.put(:question_key, "optional_x")
          |> annotate_optional_x_trace(chosen, plan.meta)

        {chosen, trace, ctx}
    end
  end

  @doc false
  def optional_x_decision_summary(answer, meta) when is_map(meta) do
    permitted = Map.get(meta, :permitted_policy, :auto)

    {kind, amount, source_policy} =
      case answer do
        {:auto_pay_optional_x, x, pol} when is_integer(x) and x >= 0 and is_atom(pol) ->
          {:pay, x, pol}

        {:auto_pay_x, x, pol} when is_integer(x) and x >= 0 and is_atom(pol) ->
          {:pay, x, pol}

        {:pay_x, x, _alloc} when is_integer(x) and x >= 0 ->
          {:pay, x, :pool}

        ans when ans in [false, :decline] ->
          {:decline, nil, nil}

        {:respond, _pid, {:auto_pay_x, x, pol}} when is_integer(x) and x >= 0 and is_atom(pol) ->
          {:pay, x, pol}

        {:respond, _pid, {:pay_x, x, _alloc}} when is_integer(x) and x >= 0 ->
          {:pay, x, :pool}

        {:respond, _pid, ans} when ans in [false, :decline] ->
          {:decline, nil, nil}

        _ ->
          {:malformed, nil, nil}
      end

    %{
      kind: kind,
      amount: amount,
      source_policy: source_policy,
      permitted_policy: permitted,
      explicit_opt_in?: source_policy == :all_sources,
      manland_exclude_oid: Map.get(meta, :manland_exclude_oid),
      verified_values: Map.get(meta, :verified_values, []),
      unknown_values: Map.get(meta, :unknown_values, []),
      excluded_values: Map.get(meta, :excluded_values, []),
      out_of_window?: Map.get(meta, :out_of_window?, false)
    }
  end

  defp annotate_optional_x_trace(nil, _answer, _meta), do: nil

  defp annotate_optional_x_trace(trace, answer, meta) when is_map(trace) and is_map(meta) do
    trace
    |> Map.put(:optional_x_policy, meta.permitted_policy)
    |> Map.put(:optional_x_decision, optional_x_decision_summary(answer, meta))
  end

  defp optional_x_bounds_instructions(bounds, plan) do
    permitted = plan.meta.permitted_policy
    verified_vals = plan.meta.verified_values
    unknown_vals = plan.meta.unknown_values
    excluded_vals = plan.meta.excluded_values
    window_str = "#{bounds.window_min}..#{bounds.probed_max}"

    proven_part =
      case verified_vals do
        [] ->
          "No X value was engine-verified under #{inspect(permitted)} in #{window_str}."

        vals ->
          if permitted == :all_sources and bounds.manual_only_values != [] do
            safe_part =
              case bounds.auto_reachable_values do
                [] -> "No safe :auto values"
                svals -> "Safe :auto covers X = #{Enum.join(svals, ", ")}"
              end

            "#{safe_part}; explicit :all_sources opt-in unlocks X = #{Enum.join(bounds.manual_only_values, ", ")} (side-effecting sources)."
          else
            "Engine-verified #{inspect(permitted)} payment covers X = #{Enum.join(vals, ", ")}."
          end
      end

    zero_part =
      if Map.get(bounds, :zero_allowed?, false) do
        " Paying X = 0 is distinct from declining."
      else
        ""
      end

    unknown_part =
      if unknown_vals != [] do
        reasons = Enum.map_join(bounds.unknown_reasons, ", ", &inspect/1)
        offered_str = Enum.join(unknown_vals, ", ")

        " Unverified conservative options (#{offered_str}) remain unresolved (#{reasons}); no exact maximum is claimed."
      else
        ""
      end

    excluded_part =
      case excluded_vals do
        [] ->
          ""

        vals ->
          " Excluded by #{inspect(permitted)} policy: X = #{Enum.join(vals, ", ")} are feasible only under :all_sources (such as life-paying or side-effect mana sources) and require explicit opt-in."
      end

    cap_part =
      cond do
        bounds.exact_max? and is_integer(bounds.max_proven_value) ->
          " Exact maximum X is #{bounds.max_proven_value}."

        bounds.unexamined_below? and bounds.unexamined_above? ->
          " Probed #{window_str} (menu limit #{bounds.menu_limit}); out-of-window values remain below #{bounds.window_min} and above #{bounds.probed_max}."

        bounds.unexamined_below? ->
          " Probed #{window_str}; out-of-window values remain below #{bounds.window_min}."

        bounds.truncated? ->
          " Menu truncated at limit #{bounds.menu_limit} (probed #{window_str}; out-of-window values remain above #{bounds.probed_max}, estimate ~#{plan.avail} mana)."

        bounds.unexamined_above? ->
          " Probed #{window_str} (menu limit #{bounds.menu_limit}); out-of-window values remain above #{bounds.probed_max}."

        true ->
          ""
      end

    "Choose how much X to pay or decline payment. #{proven_part}#{zero_part}#{unknown_part}#{excluded_part}#{cap_part}"
  end

  defp empty_numeric_fallback(proj, prompt, bounds, kind, tag, min_val) do
    verdicts = Map.get(bounds, :verdicts, %{})
    error = Map.get(bounds, :error)
    min_disproven? = Map.get(verdicts, min_val) == :unreachable
    unexamined_above? = Map.get(bounds, :unexamined_above?, false)
    unexamined_below? = Map.get(bounds, :unexamined_below?, false)
    budget_exhausted? = Map.get(bounds, :budget_exhausted?, false)
    proven_impossible? = Map.get(bounds, :proven_impossible?, false)
    probed_max = Map.get(bounds, :examined_max) || Map.get(bounds, :probed_max)
    window_str = bounds_window_text(bounds)

    min_note =
      if min_disproven?,
        do: " (min #{min_val} ruled out by engine)",
        else: ""

    extra_notes =
      []
      |> then(&if(budget_exhausted?, do: ["search budget exhausted" | &1], else: &1))
      |> then(
        &if(unexamined_below?,
          do: ["unexamined values remain below #{Map.get(bounds, :window_min)}" | &1],
          else: &1
        )
      )
      |> then(
        &if(unexamined_above? and is_integer(probed_max),
          do: ["unexamined values remain above #{probed_max}" | &1],
          else: &1
        )
      )
      |> Enum.reverse()
      |> case do
        [] -> ""
        list -> "; " <> Enum.join(list, "; ")
      end

    cond do
      Map.get(prompt, :cancellable?, false) == true and not is_nil(error) ->
        reason =
          "choice_bounds_error_cancel: choice_bounds failed (#{inspect(error)}); cancelling"

        {:cancel, "Cancel (bounds query error: #{inspect(error)})", reason}

      Map.get(prompt, :cancellable?, false) == true ->
        reason =
          "limited_search_empty_menu_cancel: probed #{window_str} found no reachable #{tag} values#{min_note}#{extra_notes}; cancelling"

        {:cancel, "Cancel (no reachable #{tag} in #{window_str})", reason}

      true ->
        heur_ans = raw_heuristic_preference(proj, prompt)
        heur_disproven? = Map.get(verdicts, heur_ans) == :unreachable

        chosen =
          cond do
            is_integer(heur_ans) and not heur_disproven? ->
              heur_ans

            unexamined_above? and is_integer(probed_max) ->
              probed_max + 1

            unexamined_below? ->
              min_val

            is_integer(heur_ans) ->
              heur_ans

            true ->
              min_val
          end

        label = format_unverified_numeric_label(kind, chosen)

        prefix =
          cond do
            not is_nil(error) -> "choice_bounds_error_fallback"
            proven_impossible? -> "proven_impossible_non_cancellable_fallback"
            true -> "limited_search_empty_menu_fallback"
          end

        detail =
          if not is_nil(error),
            do: "choice_bounds failed (#{inspect(error)}); non-cancellable fallback #{label}",
            else:
              "probed #{window_str} found no reachable #{tag} values#{min_note}#{extra_notes}; non-cancellable fallback #{label}"

        {chosen, label, "#{prefix}: #{detail}"}
    end
  end

  defp incomplete_singleton_reason(tag, bounds, only_val, status) do
    window_str = bounds_window_text(bounds)
    probed_max = Map.get(bounds, :examined_max) || Map.get(bounds, :probed_max)

    details =
      []
      |> then(fn acc ->
        if Map.get(bounds, :budget_exhausted?, false),
          do: ["search budget exhausted" | acc],
          else: acc
      end)
      |> then(fn acc ->
        if Map.get(bounds, :unexamined_below?, false),
          do: ["unexamined values remain below #{Map.get(bounds, :window_min)}" | acc],
          else: acc
      end)
      |> then(fn acc ->
        if Map.get(bounds, :unexamined_above?, false) do
          note =
            if is_integer(probed_max),
              do: "unexamined values remain above #{probed_max}",
              else: "unexamined values remain above window"

          [note | acc]
        else
          acc
        end
      end)
      |> then(fn acc ->
        if Map.get(bounds, :has_unknown?, false),
          do: [
            "unresolved verdicts (#{Enum.map_join(Map.get(bounds, :unknown_reasons, []), ", ", &inspect/1)})"
            | acc
          ],
          else: acc
      end)
      |> then(fn acc ->
        if status == :unknown, do: ["selected option itself is unverified" | acc], else: acc
      end)
      |> Enum.reverse()
      |> Enum.join("; ")

    "limited_search_incomplete_singleton: probed #{window_str} found only #{tag} = #{only_val} (#{details})"
  end

  defp limited_search_fallback_trace(proj, kind, qkey, question, ans, label, reason, ctx) do
    ctx2 = bump_fallback(ctx)
    headline = label || format_prompt_answer_headline(kind, ans, proj)

    trace =
      base_trace(proj, ctx2, kind, headline, question, :heuristic, %{
        latency_ms: 0,
        input_tokens: 0
      })
      |> Map.put(:question_key, qkey)
      |> Map.put(:options, [%{label: headline, prob: nil, score: nil, chosen?: true}])
      |> Map.put(:fallback?, true)
      |> Map.put(:fallback_reason, reason)

    {ans, trace, ctx2}
  end

  defp optional_cost_bounds_note(%{has_unknown?: true, unknown_reasons: reasons}) do
    " (Engine payment feasibility is unverified: #{Enum.map_join(reasons, ", ", &inspect/1)}; do not assume payment is guaranteed or impossible.)"
  end

  defp optional_cost_bounds_note(%{manual_only?: true}) do
    " (Automatic :auto sources alone cannot pay this cost, but :all_sources payment such as life-paying or side-effect mana sources can pay it.)"
  end

  defp optional_cost_bounds_note(_), do: ""

  defp shockland_curve_decision(proj) do
    me = proj.viewer_id
    avail_now = ActionDedup.total_available_mana(proj, me)
    next_mana = avail_now + 1

    spells =
      (get_in(proj, [:players, me, :hand]) || [])
      |> Enum.reject(&(:land in List.wrap(Map.get(&1, :types, []))))

    mvs =
      spells
      |> Enum.map(fn c -> {c.name, object_mana_value(c)} end)
      |> Enum.filter(fn {_n, mv} -> is_integer(mv) and mv > 0 end)

    unlocked = Enum.find(mvs, fn {_n, mv} -> mv == next_mana end)

    sorted_mvs = mvs |> Enum.map(&elem(&1, 1)) |> Enum.sort()

    can_double_spell? =
      case sorted_mvs do
        [a, b | _] -> a + b == next_mana or (a + b <= next_mana and a + b > avail_now)
        _ -> false
      end

    has_equip_or_ab? =
      proj
      |> Map.get(:battlefield, [])
      |> Enum.any?(fn o ->
        o.controller_id == me and
          Enum.any?(Map.get(o, :abilities, []), fn ab ->
            d = String.downcase(to_string(Map.get(ab, :text, "")))
            String.starts_with?(String.trim(d), "equip")
          end)
      end)

    cond do
      unlocked != nil ->
        {name, _mv} = unlocked

        {:shockland_choice, :pay,
         "gives you #{next_mana} mana to cast #{name} on curve right now!"}

      can_double_spell? ->
        {:shockland_choice, :pay, "gives you #{next_mana} mana to double-spell this turn!"}

      has_equip_or_ab? and next_mana >= 2 ->
        {:shockland_choice, :neutral, ""}

      true ->
        {:shockland_choice, :decline,
         "no spell in hand needs this extra untapped mana (you already have #{avail_now} mana)!"}
    end
  end

  defp optional_cost_stack_hint(proj, cost_str, avail) do
    case Map.get(proj, :stack, []) do
      [top | _] ->
        info = Map.get(top, :stack_info, %{})

        txt =
          String.downcase(
            to_string(
              Map.get(info, :rules_text) || Map.get(info, :text) ||
                Enum.map_join(
                  Map.get(top, :abilities, []),
                  " ",
                  &to_string(Map.get(&1, :text, ""))
                )
            )
          )

        if String.contains?(txt, "counter target") and String.contains?(txt, "unless") do
          tgt_name =
            case Map.get(info, :targets, []) do
              [{:object, tid} | _] ->
                case StateFormatter.find_object(proj, tid) do
                  %{name: n} when is_binary(n) -> n
                  _ -> "your spell"
                end

              _ ->
                "your spell"
            end

          if String.contains?(txt, "tap all lands") do
            " #{top.name} is countering your #{tgt_name} unless you pay #{cost_str} — you have #{avail} mana available! PAY to save #{tgt_name} (if you decline, #{tgt_name} is countered AND all your lands tap anyway!)."
          else
            " #{top.name} is countering your #{tgt_name} unless you pay #{cost_str} — you have #{avail} mana available. Paying #{cost_str} saves your #{tgt_name}!"
          end
        else
          ""
        end

      _ ->
        ""
    end
  end

  defp check_kicker_affordability(proj, cost_text) when is_binary(cost_text) do
    trimmed = String.trim(cost_text)

    with true <- Regex.match?(~r/^(\{[^}]+\})+$/, trimmed),
         kicker_mv when is_integer(kicker_mv) <- parse_mana_text_mv(trimmed),
         [top | _] <- Map.get(proj, :stack, []),
         true <- not has_cost_reduction_text?(top),
         base_mv when is_integer(base_mv) <- object_mana_value(top) do
      avail = ActionDedup.total_available_mana(proj, proj.viewer_id)
      needed = base_mv + kicker_mv

      if avail < needed,
        do: {:unaffordable, avail, needed},
        else: {:affordable, avail, needed}
    else
      _ -> :unknown
    end
  end

  defp check_kicker_affordability(_proj, _cost_text), do: :unknown

  defp parse_mana_text_mv(text) do
    tokens = Regex.scan(~r/\{([^}]+)\}/, text)

    Enum.reduce_while(tokens, 0, fn [_, sym], acc ->
      cond do
        sym in ["X", "Y", "Z"] ->
          {:halt, nil}

        Regex.match?(~r/^\d+$/, sym) ->
          {:cont, acc + String.to_integer(sym)}

        true ->
          {:cont, acc + 1}
      end
    end)
  end

  defp object_mana_value(%{mana_cost: cost}) when is_map(cost) and map_size(cost) > 0 do
    Enum.reduce_while(cost, 0, fn
      {:X, _}, _acc -> {:halt, nil}
      {_k, n}, acc when is_integer(n) -> {:cont, acc + n}
      _, acc -> {:cont, acc}
    end)
  end

  defp object_mana_value(_), do: nil

  defp has_cost_reduction_text?(obj) do
    text =
      obj
      |> Map.get(:abilities, [])
      |> Enum.map_join(" ", &to_string(Map.get(&1, :text, "")))
      |> Kernel.<>(" ")
      |> Kernel.<>(to_string(get_in(obj, [:stack_info, :rules_text]) || ""))
      |> String.downcase()

    Enum.any?(["affinity", "convoke", "delve", "improvise", "costs {", "cost {"], fn kw ->
      String.contains?(text, kw)
    end)
  end

  defp enrich_may_description(raw_desc, proj) do
    if String.length(to_string(raw_desc)) < 28 do
      case Map.get(proj, :stack, []) do
        [top | _] ->
          info = Map.get(top, :stack_info, %{})
          src = top.name || Map.get(info, :source_name)
          rules = Map.get(info, :rules_text) || Map.get(info, :text)

          cond do
            is_binary(src) and is_binary(rules) and rules != "" -> "#{src}: #{rules}"
            is_binary(src) -> "#{src}: #{raw_desc}"
            true -> raw_desc
          end

        _ ->
          raw_desc
      end
    else
      raw_desc
    end
  end

  defp ask_mulligan_decision(proj, opts, input, ctx, fallback) do
    mull_n = Map.get(opts, :mulligans_taken) || Map.get(opts, :mulligan_count, 0)
    keep_cards = Map.get(opts, :hand_size) || max(7 - mull_n, 0)
    next_keep = max(keep_cards - 1, 0)

    seat_role =
      if List.first(Map.get(proj, :turn_order, [])) == proj.viewer_id,
        do: "on the PLAY (going first)",
        else: "on the DRAW (going second, drawing on turn 1)"

    question =
      if mull_n == 0,
        do: "Keep opening 7-card hand?",
        else: "Keep #{keep_cards}-card hand (after mulligan ##{mull_n})?"

    mull_caution =
      if keep_cards <= 5,
        do:
          " You are already down to #{keep_cards} cards — only mulligan again if this hand has 0 lands or cannot cast anything.",
        else:
          " Keep hands with 2-4 lands that cast your colors on curve; mulligan 0-1 land hands or 5+ land hands without early action."

    qspec = %{
      proj: proj,
      input: input,
      qkey: "keep_hand",
      kind: :mulligan,
      question: question,
      instructions:
        "You are #{seat_role}. You have taken #{mull_n} mulligan#{plural(mull_n)} so far; keeping leaves you with #{keep_cards} card#{plural(keep_cards)}, while mulliganing again drops you to #{next_keep} card#{plural(next_keep)}. " <>
          "Should you KEEP this opening hand?" <> mull_caution,
      labels: {"Keep (#{keep_cards} cards)", "Mulligan (to #{next_keep})"}
    }

    {keep?, trace, ctx} =
      ask_noul(qspec, ctx, fn c ->
        {ans, c2} = fallback.(c)
        {ans == :keep, c2}
      end)

    {if(keep?, do: :keep, else: :mulligan), trace, ctx}
  end

  defp annotate_priority_items(items, proj) do
    me = proj.viewer_id
    opp_id = Enum.find(Map.get(proj, :turn_order, []), &(&1 != me))
    opp_life = if opp_id, do: get_in(proj, [:players, opp_id, :life]), else: nil

    opp_untapped =
      if opp_id, do: ActionDedup.estimated_available_mana(proj, opp_id), else: nil

    by_id = StateFormatter.index_objects(proj)

    Enum.map(items, fn {act, api, pretty} ->
      extra =
        ""
        |> then(&maybe_tag_lethal_burn(&1, act, by_id, opp_life))
        |> then(&maybe_tag_land_sacrifice_alt_cost(&1, act, by_id, proj, opp_life, items))
        |> then(&maybe_tag_sac_pump_ability(&1, act, by_id, proj, opp_life))
        |> then(&maybe_tag_tapland_sequencing(&1, act, by_id, proj, items))
        |> then(&maybe_tag_sweeper_value(&1, act, by_id, proj))
        |> then(&maybe_tag_draw_timing(&1, act, by_id, proj))
        |> then(&maybe_tag_flash_blocker(&1, act, by_id, proj))
        |> then(&maybe_tag_prowess_sequencing(&1, act, by_id, proj, items))
        |> then(&maybe_tag_precombat_attack_bonus(&1, act, by_id, proj))
        |> then(&maybe_tag_precombat_sac_ping(&1, act, by_id, proj, opp_life))
        |> then(&maybe_tag_unequipped_equip(&1, act, by_id))
        |> then(&maybe_tag_counterspell(&1, act, by_id, proj, opp_untapped))
        |> then(&maybe_tag_cost_reduction(&1, act, by_id, proj))
        |> then(&maybe_tag_free_zero_permanent(&1, act, by_id))

      {act, api <> extra, pretty}
    end)
  end

  defp maybe_tag_land_sacrifice_alt_cost(
         acc,
         {:cast_spell, oid, opts},
         by_id,
         proj,
         opp_life,
         items
       )
       when is_map(opts) do
    case Map.get(by_id, oid) do
      %{abilities: abs} when is_list(abs) ->
        text =
          abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

        dmg = extract_face_burn_damage(text)
        is_lethal? = is_integer(opp_life) and opp_life > 0 and dmg >= opp_life

        cond do
          Map.get(opts, :using) == :alternative and
              Regex.match?(~r/sacrifice .*?(?:mountain|island|swamp|plains|forest|land)/, text) ->
            my_lands =
              proj
              |> Map.get(:battlefield, [])
              |> Enum.count(
                &(&1.controller_id == proj.viewer_id and :land in Map.get(&1, :types, []))
              )

            cond do
              is_lethal? ->
                acc

              my_lands <= 4 ->
                acc <>
                  " [WARNING: SACRIFICES YOUR LANDS (you only have #{my_lands}) — SAVE FOR LETHAL!]"

              true ->
                acc <> " [sacrifices lands]"
            end

          not is_lethal? and dmg > 0 and
            String.contains?(
              text,
              "as an additional cost to cast this spell, sacrifice an artifact"
            ) and
            (Map.get(proj, :turn_number) || 99) <= 6 and
            is_integer(opp_life) and opp_life >= 12 and
              has_other_permanent_cast?(items, oid, by_id) ->
            acc <>
              " [sacrifices an artifact — consider developing board first or saving for lethal]"

          true ->
            acc
        end

      _ ->
        acc
    end
  end

  defp maybe_tag_land_sacrifice_alt_cost(acc, _act, _by_id, _proj, _opp_life, _items), do: acc

  # Guard sacrifice-a-permanent pump abilities (Arcbound Ravager, Nantuko Husk,
  # Carrion Feeder, etc.) against casually eating lands/board on empty stack or
  # fatally self-sacrificing when they are the only eligible permanent.
  defp maybe_tag_sac_pump_ability(acc, {:activate_ability, oid, ab_id}, by_id, proj, opp_life) do
    case Map.get(by_id, oid) do
      %{controller_id: ctrl, abilities: abs} when ctrl == proj.viewer_id ->
        ab = Enum.find(List.wrap(abs), &(Map.get(&1, :id) == ab_id))
        down = if ab && is_binary(Map.get(ab, :text)), do: String.downcase(ab.text), else: ""

        case Regex.run(
               ~r/sacrifice (?:an?|another) (artifact|creature|permanent).*?:.*?(?:\+1\/\+1 counter|gets \+)/,
               down
             ) do
          [_, sac_type] ->
            bf = Map.get(proj, :battlefield, [])
            my_bf = Enum.filter(bf, &(&1.controller_id == ctrl))

            matching =
              case sac_type do
                "artifact" ->
                  Enum.filter(my_bf, &(:artifact in List.wrap(Map.get(&1, :types, []))))

                "creature" ->
                  Enum.filter(my_bf, &(:creature in List.wrap(Map.get(&1, :types, []))))

                _ ->
                  my_bf
              end

            other_matching = Enum.reject(matching, &(&1.object_id == oid))

            drain_count =
              Enum.count(my_bf, fn o ->
                Enum.any?(Map.get(o, :abilities, []), fn a ->
                  t = String.downcase(to_string(Map.get(a, :text, "")))

                  ((sac_type == "artifact" and String.contains?(t, "whenever an artifact is put")) or
                     (sac_type == "creature" and String.contains?(t, "whenever a creature dies"))) and
                    (String.contains?(t, "lose 1 life") or String.contains?(t, "deals 1 damage"))
                end)
              end)

            lethal_drain? =
              is_integer(opp_life) and opp_life > 0 and drain_count > 0 and
                length(matching) * drain_count >= opp_life

            has_other_artifact_creature? =
              Enum.any?(my_bf, fn o ->
                o.object_id != oid and
                  :artifact in List.wrap(Map.get(o, :types, [])) and
                  :creature in List.wrap(Map.get(o, :types, []))
              end)

            stack_empty? = Map.get(proj, :stack, []) == []

            cond do
              lethal_drain? ->
                acc <> " [LETHAL DRAIN AVAILABLE with death/artifact trigger!]"

              other_matching == [] and not has_other_artifact_creature? ->
                acc <>
                  " [WARNING: ONLY ELIGIBLE PERMANENT — sacrifices ITSELF for nothing! DO NOT activate!]"

              stack_empty? and proj.phase in [:precombat_main, :postcombat_main, :ending] ->
                other_nonlands =
                  Enum.reject(other_matching, &(:land in List.wrap(Map.get(&1, :types, []))))

                if other_nonlands == [] do
                  acc <>
                    " [WARNING: ONLY LANDS LEFT TO SACRIFICE with empty stack — DO NOT sacrifice your lands for +1/+1!]"
                else
                  acc <>
                    " [CAUTION: sacrifices your own permanent with empty stack — WAIT for combat/removal or lethal!]"
                end

              true ->
                acc
            end

          _ ->
            acc
        end

      _ ->
        acc
    end
  end

  defp maybe_tag_sac_pump_ability(acc, _act, _by_id, _proj, _opp_life), do: acc

  # When multiple land drops are available on own precombat main and NO spell in
  # hand needs an extra untapped mana this turn (not even a 1-mana instant), play
  # an unconditional tapland or tapped shockland now for free tempo / 2 life saved.
  defp maybe_tag_tapland_sequencing(acc, {:play_land, oid, _opts}, by_id, proj, items),
    do: tag_tapland_obj(acc, Map.get(by_id, oid), proj, items, by_id)

  defp maybe_tag_tapland_sequencing(acc, {:play_land, oid}, by_id, proj, items),
    do: tag_tapland_obj(acc, Map.get(by_id, oid), proj, items, by_id)

  defp maybe_tag_tapland_sequencing(acc, _act, _by_id, _proj, _items), do: acc

  defp tag_tapland_obj(acc, %{types: types, abilities: abs}, proj, items, by_id)
       when is_list(abs) do
    if proj.active_player_id == proj.viewer_id and
         proj.phase == :precombat_main and
         Map.get(proj, :stack, []) == [] and
         :land in List.wrap(types) do
      text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

      uncond_tapland? =
        String.contains?(text, "enters tapped") and not String.contains?(text, "unless") and
          not String.contains?(text, "pay 2 life")

      shockland? =
        String.contains?(text, "pay 2 life") and String.contains?(text, "enters tapped")

      if uncond_tapland? or shockland? do
        has_untapped_land_opt? =
          Enum.any?(items, fn
            {{:play_land, oid2, _}, _, _} -> untapped_land_obj?(Map.get(by_id, oid2))
            {{:play_land, oid2}, _, _} -> untapped_land_obj?(Map.get(by_id, oid2))
            _ -> false
          end)

        me = proj.viewer_id
        avail_now = ActionDedup.total_available_mana(proj, me)

        hand_needs_untapped? =
          (get_in(proj, [:players, me, :hand]) || [])
          |> Enum.reject(&(:land in List.wrap(Map.get(&1, :types, []))))
          |> Enum.any?(fn c ->
            mv = object_mana_value(c)
            is_integer(mv) and mv > 0 and mv <= avail_now + 1
          end)

        cond do
          has_untapped_land_opt? and not hand_needs_untapped? and uncond_tapland? ->
            acc <> " [GOOD TAPLAND TURN — no spell in hand needs untapped mana this turn!]"

          has_untapped_land_opt? and not hand_needs_untapped? and shockland? ->
            acc <> " [GOOD SHOCKLAND-TAPPED TURN — play tapped now to save 2 life for free!]"

          true ->
            acc
        end
      else
        acc
      end
    else
      acc
    end
  end

  defp tag_tapland_obj(acc, _obj, _proj, _items, _by_id), do: acc

  defp untapped_land_obj?(%{types: types, abilities: abs}) do
    if :land in List.wrap(types) do
      text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()
      not String.contains?(text, "enters tapped")
    else
      false
    end
  end

  defp untapped_land_obj?(_), do: false

  defp maybe_tag_flash_blocker(acc, {:cast_spell, oid, _opts}, by_id, proj),
    do: tag_flash_blocker_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_flash_blocker(acc, {:cast_spell, oid}, by_id, proj),
    do: tag_flash_blocker_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_flash_blocker(acc, _act, _by_id, _proj), do: acc

  defp tag_flash_blocker_obj(acc, %{types: types, keywords: kws}, proj) do
    step = Map.get(proj, :step) || Map.get(proj, :phase)

    if proj.active_player_id != proj.viewer_id and
         proj.phase == :combat and
         step in [:beginning_of_combat, :declare_attackers] and
         Map.get(proj, :stack, []) == [] and
         :creature in List.wrap(types) and
         :flash in List.wrap(kws) do
      by_id = StateFormatter.index_objects(proj)

      incoming_pwr =
        case get_in(proj, [:combat, :attackers]) do
          atks when is_list(atks) and atks != [] ->
            Enum.reduce(atks, 0, fn a, sum ->
              aid = Map.get(a, :attacker_id) || Map.get(a, :object_id)

              case Map.get(by_id, aid) do
                %{power: p} when is_integer(p) and p > 0 -> sum + p
                _ -> sum
              end
            end)

          _ ->
            0
        end

      my_life = get_in(proj, [:players, proj.viewer_id, :life])

      cond do
        incoming_pwr > 0 and is_integer(my_life) and incoming_pwr >= my_life ->
          acc <>
            " [LETHAL INCOMING — FLASH BLOCKER SAVES YOUR LIFE! Cast before Declare Blockers!]"

        incoming_pwr > 0 ->
          acc <> " [FLASH BLOCKER — cast now before Declare Blockers to block incoming attack!]"

        true ->
          acc
      end
    else
      acc
    end
  end

  defp tag_flash_blocker_obj(acc, _obj, _proj), do: acc

  defp maybe_tag_prowess_sequencing(acc, {:cast_spell, oid, _opts}, by_id, proj, items),
    do: tag_prowess_sequencing_obj(acc, oid, Map.get(by_id, oid), proj, items, by_id)

  defp maybe_tag_prowess_sequencing(acc, {:cast_spell, oid}, by_id, proj, items),
    do: tag_prowess_sequencing_obj(acc, oid, Map.get(by_id, oid), proj, items, by_id)

  defp maybe_tag_prowess_sequencing(acc, _act, _by_id, _proj, _items), do: acc

  defp tag_prowess_sequencing_obj(acc, self_oid, %{types: types} = obj, proj, items, by_id) do
    if proj.active_player_id == proj.viewer_id and
         proj.phase == :precombat_main and
         Map.get(proj, :stack, []) == [] and
         :creature in List.wrap(types) do
      kws = Map.get(obj, :keywords, [])

      triggers_on_noncreature? =
        :prowess in kws or
          Enum.any?(Map.get(obj, :abilities, []), fn ab ->
            d = String.downcase(to_string(Map.get(ab, :text, "")))

            String.contains?(d, "whenever you cast a noncreature") or
              String.contains?(d, "whenever you cast an instant or sorcery")
          end)

      has_noncreature_cast? =
        Enum.any?(items, fn
          {{:cast_spell, oid, _}, _, _} when oid != self_oid ->
            noncreature_spell?(Map.get(by_id, oid))

          {{:cast_spell, oid}, _, _} when oid != self_oid ->
            noncreature_spell?(Map.get(by_id, oid))

          _ ->
            false
        end)

      if triggers_on_noncreature? and has_noncreature_cast?,
        do: acc <> " [cast BEFORE noncreature spells to trigger Prowess & attack!]",
        else: acc
    else
      acc
    end
  end

  defp tag_prowess_sequencing_obj(acc, _oid, _obj, _proj, _items, _by_id), do: acc

  defp noncreature_spell?(%{types: types}) do
    t = List.wrap(types)
    :creature not in t and :land not in t
  end

  defp noncreature_spell?(_), do: false

  defp has_other_permanent_cast?(items, self_oid, by_id) do
    Enum.any?(items, fn
      {{:cast_spell, oid, _}, _, _} when oid != self_oid -> permanent_spell?(Map.get(by_id, oid))
      {{:cast_spell, oid}, _, _} when oid != self_oid -> permanent_spell?(Map.get(by_id, oid))
      _ -> false
    end)
  end

  defp permanent_spell?(%{types: types}) do
    Enum.any?([:creature, :artifact, :enchantment, :planeswalker], &(&1 in List.wrap(types)))
  end

  defp permanent_spell?(_), do: false

  defp maybe_tag_sweeper_value(acc, {:cast_spell, oid, _opts}, by_id, proj),
    do: tag_sweeper_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_sweeper_value(acc, {:cast_spell, oid}, by_id, proj),
    do: tag_sweeper_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_sweeper_value(acc, {:activate_ability, oid, ab_id}, by_id, proj) do
    case Map.get(by_id, oid) do
      %{abilities: abs} = obj ->
        case Enum.find(abs, &(Map.get(&1, :id) == ab_id)) do
          %{text: t} when is_binary(t) ->
            tag_sweeper_text(
              acc,
              String.downcase(t),
              Map.get(obj, :controller_id) || proj.viewer_id,
              proj
            )

          _ ->
            acc
        end

      _ ->
        acc
    end
  end

  defp maybe_tag_sweeper_value(acc, _act, _by_id, _proj), do: acc

  defp tag_sweeper_obj(acc, %{types: types, abilities: abs}, proj) when is_list(abs) do
    if :sorcery in List.wrap(types) or :instant in List.wrap(types) do
      text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()
      tag_sweeper_text(acc, text, proj.viewer_id, proj)
    else
      acc
    end
  end

  defp tag_sweeper_obj(acc, _obj, _proj), do: acc

  defp tag_sweeper_text(acc, text, me, proj) do
    minus_wipe = Regex.run(~r/all creatures get -\d+\/-(\d+)/, text)

    destroy_all? =
      String.contains?(text, "destroy all creatures") or
        String.contains?(text, "destroy all artifacts, creatures")

    if destroy_all? or minus_wipe != nil do
      minus_t =
        case minus_wipe do
          [_, n] -> String.to_integer(n)
          _ -> nil
        end

      bf = Map.get(proj, :battlefield, [])

      killed =
        Enum.filter(bf, fn obj ->
          :creature in Map.get(obj, :types, []) and
            if minus_t != nil do
              t = Map.get(obj, :toughness) || 0
              rem_t = max(t - Map.get(obj, :damage_marked, 0), 0)
              rem_t <= minus_t
            else
              :indestructible not in Map.get(obj, :keywords, [])
            end
        end)

      {mine, opp} = Enum.split_with(killed, &(&1.controller_id == me))
      my_n = length(mine)
      opp_n = length(opp)
      my_pwr = Enum.reduce(mine, 0, &(&2 + max(Map.get(&1, :power) || 0, 0)))
      opp_pwr = Enum.reduce(opp, 0, &(&2 + max(Map.get(&1, :power) || 0, 0)))

      cond do
        opp_n == 0 and my_n == 0 ->
          acc

        opp_n >= my_n + 2 or (opp_n >= 2 and my_n == 0) or
            (opp_pwr >= my_pwr + 5 and opp_n >= my_n) ->
          acc <>
            " [SWEEPER: destroys #{opp_n} opp (#{opp_pwr} pwr) vs #{my_n} yours (#{my_pwr} pwr) — GREAT VALUE!]"

        my_n > opp_n and my_pwr >= opp_pwr ->
          acc <>
            " [CAUTION SWEEPER: destroys #{my_n} of YOURS (#{my_pwr} pwr) vs only #{opp_n} opp (#{opp_pwr} pwr)!]"

        opp_n > 0 ->
          acc <>
            " [SWEEPER: destroys #{opp_n} opp (#{opp_pwr} pwr) vs #{my_n} yours (#{my_pwr} pwr)]"

        true ->
          acc
      end
    else
      acc
    end
  end

  defp maybe_tag_draw_timing(acc, {:cast_spell, oid, _opts}, by_id, proj),
    do: tag_draw_timing_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_draw_timing(acc, {:cast_spell, oid}, by_id, proj),
    do: tag_draw_timing_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_draw_timing(acc, {:activate_ability, oid, ab_id}, by_id, proj) do
    own_main? =
      proj.active_player_id == proj.viewer_id and
        proj.phase in [:precombat_main, :postcombat_main] and
        Map.get(proj, :stack, []) == []

    if own_main? do
      case Map.get(by_id, oid) do
        %{abilities: abs} = obj when is_list(abs) ->
          case Enum.find(abs, &(Map.get(&1, :id) == ab_id)) do
            %{text: t} when is_binary(t) ->
              down = String.downcase(t)

              pure_draw_ab? =
                String.contains?(down, "draw ") and
                  not Enum.any?(
                    ["damage", "destroy", "exile", "sacrifice", "sorcery", "create "],
                    &String.contains?(down, &1)
                  )

              cycling_ab? = Regex.match?(~r/^\s*(?:[a-z]*cycling)\b/, down)

              full_text =
                abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

              is_wipe_card? =
                String.contains?(full_text, "destroy all") or
                  String.contains?(full_text, "exile all")

              opp_nonland_cnt =
                proj
                |> Map.get(:battlefield, [])
                |> Enum.count(fn o ->
                  o.controller_id != proj.viewer_id and
                    :land not in List.wrap(Map.get(o, :types, []))
                end)

              cond do
                cycling_ab? and is_wipe_card? and opp_nonland_cnt >= 2 ->
                  acc <>
                    " [CAUTION: cycles away your board wipe while opponent has #{opp_nonland_cnt} permanents — consider casting it instead!]"

                cycling_ab? and hand_has_instant?(proj, obj.object_id) ->
                  acc <>
                    " [instant-speed cycling — usually better on opponent's end step to keep mana open]"

                pure_draw_ab? and hand_has_instant?(proj, nil) ->
                  acc <> " [instant-speed draw ability — usually better on opponent's end step]"

                true ->
                  acc
              end

            _ ->
              acc
          end

        _ ->
          acc
      end
    else
      acc
    end
  end

  defp maybe_tag_draw_timing(acc, _act, _by_id, _proj), do: acc

  defp tag_draw_timing_obj(acc, %{types: types, abilities: abs} = obj, proj)
       when is_list(abs) do
    own_main? =
      proj.active_player_id == proj.viewer_id and
        proj.phase in [:precombat_main, :postcombat_main] and
        Map.get(proj, :stack, []) == []

    if own_main? do
      t_list = List.wrap(types)
      kws = Map.get(obj, :keywords, [])
      text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

      pure_draw? =
        (String.contains?(text, "draw ") or String.contains?(text, "look at the top")) and
          not Enum.any?(
            ["deals ", "destroy ", "exile ", "counter ", "return target", "create "],
            &String.contains?(text, &1)
          )

      cond do
        pure_draw? and :sorcery in t_list ->
          if proj.phase == :precombat_main and
               (String.contains?(text, "unless you attacked this turn") or
                  String.contains?(text, "if you attacked this turn")) do
            acc
          else
            acc <> " [sorcery-speed — cast on your main phase]"
          end

        pure_draw? and :instant in t_list ->
          me = proj.viewer_id
          hand = get_in(proj, [:players, me, :hand]) || []

          my_lands =
            proj
            |> Map.get(:battlefield, [])
            |> Enum.count(&(&1.controller_id == me and :land in Map.get(&1, :types, [])))

          has_land_in_hand? = Enum.any?(hand, &(:land in Map.get(&1, :types, [])))
          not_land_starved? = has_land_in_hand? or my_lands >= 4

          if not_land_starved? and hand_has_instant?(proj, obj.object_id) do
            acc <>
              " [instant-speed draw — usually better on opponent's end step to keep mana open]"
          else
            acc
          end

        :creature in t_list and :flash in kws and :haste not in kws and
            hand_has_instant?(proj, obj.object_id) ->
          acc <> " [FLASH — can cast on opponent's turn/end step to keep mana open!]"

        :instant in t_list and proj.phase == :precombat_main and
          Regex.match?(~r/gets? \+\d+\/\+\d+/, text) and
          String.contains?(text, "until end of turn") and
            not Enum.any?(
              ["choose one", "draw", "damage", "destroy", "exile", "counter ", "create "],
              &String.contains?(text, &1)
            ) ->
          acc <>
            " [instant combat trick — usually stronger during combat after blockers are declared!]"

        true ->
          acc
      end
    else
      acc
    end
  end

  defp tag_draw_timing_obj(acc, _obj, _proj), do: acc

  defp hand_has_instant?(proj, exclude_oid) do
    hand = get_in(proj, [:players, proj.viewer_id, :hand]) || []

    Enum.any?(hand, fn c ->
      c.object_id != exclude_oid and :instant in List.wrap(Map.get(c, :types, []))
    end)
  end

  defp maybe_tag_precombat_attack_bonus(acc, {:cast_spell, oid, _opts}, by_id, proj),
    do: tag_precombat_attack_bonus_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_precombat_attack_bonus(acc, {:cast_spell, oid}, by_id, proj),
    do: tag_precombat_attack_bonus_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_precombat_attack_bonus(acc, _act, _by_id, _proj), do: acc

  defp tag_precombat_attack_bonus_obj(acc, %{abilities: abs}, proj) when is_list(abs) do
    if proj.active_player_id == proj.viewer_id and proj.phase == :precombat_main and
         Map.get(proj, :stack, []) == [] and has_ready_attacker?(proj) do
      text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

      if String.contains?(text, "if you attacked this turn") or
           String.contains?(text, "unless you attacked this turn") do
        acc <>
          " [CAUTION: DO NOT CAST PRECOMBAT — attack in combat first, then cast in postcombat main!]"
      else
        acc
      end
    else
      acc
    end
  end

  defp tag_precombat_attack_bonus_obj(acc, _obj, _proj), do: acc

  defp has_ready_attacker?(proj) do
    me = proj.viewer_id

    proj
    |> Map.get(:battlefield, [])
    |> Enum.any?(fn o ->
      o.controller_id == me and :creature in List.wrap(Map.get(o, :types, [])) and
        not Map.get(o, :tapped?, false) and
        :defender not in Map.get(o, :keywords, []) and
        (not Map.get(o, :summoning_sick?, false) or :haste in Map.get(o, :keywords, []))
    end)
  end

  defp maybe_tag_precombat_sac_ping(acc, {:activate_ability, oid, ab_id}, by_id, proj, opp_life) do
    if proj.active_player_id == proj.viewer_id and
         proj.phase in [:precombat_main, :postcombat_main] and
         Map.get(proj, :stack, []) == [] do
      case Map.get(by_id, oid) do
        %{controller_id: ctrl, types: types} = obj when ctrl == proj.viewer_id ->
          kws = Map.get(obj, :keywords, [])

          can_atk? =
            proj.phase == :precombat_main and
              :creature in List.wrap(types) and not Map.get(obj, :tapped?, false) and
              :defender not in kws and
              (not Map.get(obj, :summoning_sick?, false) or :haste in kws)

          ab = Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id))
          down = if ab && is_binary(Map.get(ab, :text)), do: String.downcase(ab.text), else: ""

          if String.contains?(down, "sacrifice ") do
            cond do
              String.contains?(down, "deals 1 damage") and can_atk? and
                  (not is_integer(opp_life) or opp_life > 1) ->
                if opp_has_creature_within_toughness?(proj, ctrl, 1),
                  do: acc,
                  else:
                    acc <>
                      " [sacrifices attacker — attack first or save to kill a 1-toughness threat!]"

              match = Regex.run(~r/gets -\d+\/-(\d+)/, down) ->
                [_, mt_str] = match
                {mt, _} = Integer.parse(mt_str)

                if opp_has_creature_within_toughness?(proj, ctrl, mt),
                  do: acc,
                  else:
                    acc <>
                      " [CAUTION: sacrifices your creature and CANNOT kill any opponent creature (no opp creature with toughness <= #{mt})!]"

              true ->
                acc
            end
          else
            acc
          end

        _ ->
          acc
      end
    else
      acc
    end
  end

  defp maybe_tag_precombat_sac_ping(acc, _act, _by_id, _proj, _opp_life), do: acc

  defp opp_has_creature_within_toughness?(proj, ctrl, threshold) do
    proj
    |> Map.get(:battlefield, [])
    |> Enum.any?(fn o ->
      o.controller_id != ctrl and :creature in List.wrap(Map.get(o, :types, [])) and
        is_integer(o.toughness) and o.toughness - Map.get(o, :damage_marked, 0) <= threshold
    end)
  end

  defp maybe_tag_counterspell(acc, {:cast_spell, oid, _opts}, by_id, proj, opp_untapped),
    do: tag_counterspell_obj(acc, Map.get(by_id, oid), proj, opp_untapped)

  defp maybe_tag_counterspell(acc, {:cast_spell, oid}, by_id, proj, opp_untapped),
    do: tag_counterspell_obj(acc, Map.get(by_id, oid), proj, opp_untapped)

  defp maybe_tag_counterspell(acc, _act, _by_id, _proj, _opp_untapped), do: acc

  defp tag_counterspell_obj(acc, %{abilities: abs} = obj, proj, opp_untapped)
       when is_list(abs) and is_integer(opp_untapped) do
    text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

    opp_spell_name =
      case Map.get(proj, :stack, []) do
        [top | _] ->
          if top.controller_id != proj.viewer_id and
               get_in(top, [:stack_info, :kind]) in [nil, :spell],
             do: top.name,
             else: nil

        _ ->
          nil
      end

    cond do
      match = Regex.run(~r/counter target .*? unless its controller pays \{(\d+)\}/, text) ->
        [_, tax_str] = match

        case Integer.parse(tax_str) do
          {tax, ""} when opp_untapped >= tax ->
            acc <> " [NOTE: opp has #{opp_untapped} untapped mana and CAN pay {#{tax}}]"

          {tax, ""} ->
            acc <>
              " [HARD COUNTER — opp only has #{opp_untapped} untapped mana, CANNOT pay {#{tax}}!]"

          _ ->
            acc
        end

      String.contains?(text, "counter target") and String.contains?(text, "pays {x}") and
          opp_spell_name != nil ->
        my_avail = ActionDedup.total_available_mana(proj, proj.viewer_id)

        non_x_mv =
          obj
          |> Map.get(:mana_cost, %{})
          |> Enum.reduce(0, fn
            {:X, _}, s -> s
            {_k, n}, s when is_integer(n) -> s + n
            _, s -> s
          end)

        max_x = max(my_avail - non_x_mv, 0)

        if max_x > opp_untapped do
          acc <>
            " [HARD COUNTER — with X=#{opp_untapped + 1} opp cannot pay, counters #{opp_spell_name}!]"
        else
          acc <> " [NOTE: opp has #{opp_untapped} untapped mana and CAN pay max X=#{max_x}]"
        end

      opp_spell_name != nil and
        Regex.match?(
          ~r/counter target (?:spell|creature spell|noncreature spell|artifact or enchantment spell|instant or sorcery spell)/,
          text
        ) and not String.contains?(text, "unless") ->
        acc <> " [HARD COUNTER — stops opp's #{opp_spell_name}!]"

      true ->
        acc
    end
  end

  defp tag_counterspell_obj(acc, _obj, _proj, _opp_untapped), do: acc

  defp maybe_tag_free_zero_permanent(acc, {:cast_spell, oid, opts}, by_id) do
    if Map.get(opts || %{}, :using) in [nil, :normal] and
         zero_mana_permanent?(Map.get(by_id, oid)),
       do: acc <> " [FREE 0-mana play]",
       else: acc
  end

  defp maybe_tag_free_zero_permanent(acc, {:cast_spell, oid}, by_id) do
    if zero_mana_permanent?(Map.get(by_id, oid)), do: acc <> " [FREE 0-mana play]", else: acc
  end

  defp maybe_tag_free_zero_permanent(acc, _act, _by_id), do: acc

  # Annotate spells with cost reduction (Affinity, Delve, graveyard inst/sorc
  # discount like Tolarian Terror/Cryptic Serpent) with their actual effective
  # mana cost so Jev doesn't avoid casting a {U} Thoughtcast or {U}{U} Dig
  # Through Time because of its high printed mana cost.
  defp maybe_tag_cost_reduction(acc, {:cast_spell, oid, opts}, by_id, proj) do
    if Map.get(opts || %{}, :using) in [nil, :normal],
      do: tag_cost_reduction_obj(acc, Map.get(by_id, oid), proj),
      else: acc
  end

  defp maybe_tag_cost_reduction(acc, {:cast_spell, oid}, by_id, proj),
    do: tag_cost_reduction_obj(acc, Map.get(by_id, oid), proj)

  defp maybe_tag_cost_reduction(acc, _act, _by_id, _proj), do: acc

  defp tag_cost_reduction_obj(acc, %{mana_cost: mc, abilities: abs} = obj, proj)
       when is_map(mc) and is_list(abs) do
    generic = Map.get(mc, :generic, 0)

    if is_integer(generic) and generic > 0 do
      base_mv = object_mana_value(obj)
      colored_mv = if is_integer(base_mv), do: base_mv - generic, else: nil

      if is_integer(base_mv) and is_integer(colored_mv) do
        me = proj.viewer_id
        kws = Map.get(obj, :keywords, [])
        text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

        discount =
          cond do
            String.contains?(text, "affinity for artifacts") ->
              proj
              |> Map.get(:battlefield, [])
              |> Enum.count(
                &(&1.controller_id == me and :artifact in List.wrap(Map.get(&1, :types, [])))
              )

            String.contains?(text, "for each instant and sorcery card in your graveyard") ->
              (get_in(proj, [:players, me, :graveyard]) || [])
              |> Enum.count(fn c ->
                t = List.wrap(Map.get(c, :types, []))
                :instant in t or :sorcery in t
              end)

            :delve in kws or Regex.match?(~r/\bdelve\b/, text) ->
              length(get_in(proj, [:players, me, :graveyard]) || [])

            true ->
              0
          end

        eff_mv = colored_mv + max(generic - discount, 0)

        cond do
          discount > 0 and eff_mv == 0 ->
            acc <> " [FREE 0-mana play via cost reduction!]"

          discount > 0 and eff_mv < base_mv ->
            acc <> " [COST-REDUCED to #{eff_mv} mana!]"

          true ->
            acc
        end
      else
        acc
      end
    else
      acc
    end
  end

  defp tag_cost_reduction_obj(acc, _obj, _proj), do: acc

  defp soft_x_counter_hint(proj, opts, max_x) do
    obj = find_choose_x_source(proj, opts)

    text =
      if is_map(obj) do
        obj
        |> Map.get(:abilities, [])
        |> Enum.map_join(" ", &to_string(Map.get(&1, :text, "")))
        |> String.downcase()
      else
        ""
      end

    if String.contains?(text, "counter target") and String.contains?(text, "pays {x}") do
      opp_id = Enum.find(Map.get(proj, :turn_order, []), &(&1 != proj.viewer_id))
      opp_u = if opp_id, do: ActionDedup.estimated_available_mana(proj, opp_id), else: 0
      needed = opp_u + 1

      if needed <= max_x do
        " Opponent has #{opp_u} untapped mana — choosing X = #{needed} guarantees countering their spell!"
      else
        " Opponent has #{opp_u} untapped mana — even max X = #{max_x} can be paid by opponent."
      end
    else
      ""
    end
  end

  defp maybe_tag_lethal_burn(acc, {:cast_spell, oid, _opts}, by_id, opp_life),
    do: tag_lethal_burn_obj(acc, Map.get(by_id, oid), opp_life)

  defp maybe_tag_lethal_burn(acc, {:cast_spell, oid}, by_id, opp_life),
    do: tag_lethal_burn_obj(acc, Map.get(by_id, oid), opp_life)

  defp maybe_tag_lethal_burn(acc, _act, _by_id, _opp_life), do: acc

  defp tag_lethal_burn_obj(acc, %{abilities: abs}, opp_life)
       when is_list(abs) and is_integer(opp_life) and opp_life > 0 do
    text = Enum.map_join(abs, " ", &to_string(Map.get(&1, :text, "")))
    dmg = extract_face_burn_damage(text)

    if dmg >= opp_life,
      do: acc <> " [LETHAL — deals #{dmg} to opponent at #{opp_life} life!]",
      else: acc
  end

  defp tag_lethal_burn_obj(acc, _obj, _opp_life), do: acc

  defp extract_face_burn_damage(text) when is_binary(text) do
    down = String.downcase(text)

    case Regex.run(
           ~r/deals (\d+) damage to (?:any target|target player|target opponent|each opponent|each player)/,
           down
         ) do
      [_, n_str] ->
        case Integer.parse(n_str) do
          {n, ""} -> n
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp maybe_tag_unequipped_equip(acc, {:activate_ability, oid, ab_id}, by_id) do
    case Map.get(by_id, oid) do
      %{attached_to: nil, subtypes: subtypes} = obj ->
        if "Equipment" in List.wrap(subtypes) and equip_ab_id?(obj, ab_id),
          do: acc <> " [currently unequipped]",
          else: acc

      _ ->
        acc
    end
  end

  defp maybe_tag_unequipped_equip(acc, _act, _by_id), do: acc

  defp equip_ab_id?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: t} when is_binary(t) ->
        String.starts_with?(String.downcase(String.trim(t)), "equip")

      _ ->
        false
    end
  end

  defp priority_contextual_cautions(items, proj, tactical?) do
    descs = Enum.map(items, fn {_act, api, _pretty} -> String.downcase(api) end)

    wipe? =
      Enum.any?(descs, fn d ->
        Enum.any?(
          [
            "wrath of god",
            "day of judgment",
            "languish",
            "akroma's vengeance",
            "nevinyrral's disk",
            "cataclysm",
            "armageddon",
            "destroy all"
          ],
          &String.contains?(d, &1)
        )
      end)

    sac? = Enum.any?(descs, &String.contains?(&1, "sacrifice"))
    pain? = Enum.any?(descs, &String.contains?(&1, "painland"))

    base =
      ""
      |> then(
        &if(wipe?,
          do: &1 <> " Don't wipe the board when you are already ahead.",
          else: &1
        )
      )
      |> then(
        &if(sac?,
          do: &1 <> " Don't sacrifice permanents without a decisive reason.",
          else: &1
        )
      )
      |> then(
        &if(pain?,
          do: &1 <> " Don't die to painland damage.",
          else: &1
        )
      )

    if tactical? do
      base <> combined_lethal_burn_cue(items, proj) <> universal_tactical_cues(items, proj)
    else
      base
    end
  end

  defp combined_lethal_burn_cue(items, proj) do
    me = proj.viewer_id
    opp_id = Enum.find(Map.get(proj, :turn_order, []), &(&1 != me))
    opp_life = if opp_id, do: get_in(proj, [:players, opp_id, :life]), else: nil

    if is_integer(opp_life) and opp_life > 0 and Map.get(proj, :stack, []) == [] do
      by_id = StateFormatter.index_objects(proj)
      avail = ActionDedup.total_available_mana(proj, me)

      burn_entries =
        items
        |> Enum.flat_map(fn
          {{:cast_spell, oid, opts}, _api, _p} ->
            burn_spell_entry(Map.get(by_id, oid), opts)

          {{:cast_spell, oid}, _api, _p} ->
            burn_spell_entry(Map.get(by_id, oid), %{})

          _ ->
            []
        end)
        |> Enum.sort_by(fn {dmg, mv} -> {-dmg, mv} end)

      {total_dmg, count, _rem} =
        Enum.reduce(burn_entries, {0, 0, avail}, fn {dmg, mv}, {sum, cnt, left} ->
          if mv <= left, do: {sum + dmg, cnt + 1, left - mv}, else: {sum, cnt, left}
        end)

      if count >= 2 and total_dmg >= opp_life do
        " COMBINED LETHAL BURN IN HAND: Your burn spells deal #{total_dmg} total face damage right now — LETHAL against opponent at #{opp_life} life! Point burn at the opponent to win!"
      else
        ""
      end
    else
      ""
    end
  end

  defp burn_spell_entry(%{abilities: abs, mana_cost: cost} = _obj, opts) when is_list(abs) do
    text = Enum.map_join(abs, " ", &to_string(Map.get(&1, :text, "")))
    dmg = extract_face_burn_damage(text)

    if dmg > 0 do
      using = Map.get(opts || %{}, :using) || Map.get(opts || %{}, :method) || :normal

      mv =
        if using == :alternative do
          0
        else
          Enum.reduce(cost || %{}, 0, fn
            {:X, _}, acc -> acc
            {_k, n}, acc when is_integer(n) -> acc + n
            _, acc -> acc
          end)
        end

      [{dmg, mv}]
    else
      []
    end
  end

  defp burn_spell_entry(_, _), do: []

  defp universal_tactical_cues(items, proj) do
    own_main? =
      proj.active_player_id == proj.viewer_id and
        proj.phase in [:precombat_main, :postcombat_main]

    opp_end_step? =
      proj.active_player_id != proj.viewer_id and
        (proj.step || proj.phase) == :end_step and
        Map.get(proj, :stack, []) == []

    cond do
      own_main? ->
        own_main_tactical_cues(items, proj)

      opp_end_step? ->
        opp_end_step_tactical_cues(items, proj)

      true ->
        ""
    end
  end

  defp opp_end_step_tactical_cues(items, proj) do
    by_id = StateFormatter.index_objects(proj)

    has_end_step_value? =
      Enum.any?(items, fn
        {{:cast_spell, oid, _}, _, _} ->
          end_step_value_spell?(Map.get(by_id, oid))

        {{:cast_spell, oid}, _, _} ->
          end_step_value_spell?(Map.get(by_id, oid))

        {{:activate_ability, oid, ab_id}, _, _} ->
          end_step_value_ability?(Map.get(by_id, oid), ab_id)

        _ ->
          false
      end)

    if has_end_step_value? do
      " OPPONENT'S END STEP (your lands untap next!): Spend leftover mana NOW on instant-speed draw/cantrips, flash creatures, cycling, or value activations rather than letting mana go to waste."
    else
      ""
    end
  end

  defp end_step_value_spell?(obj) do
    instant_draw_or_flash?(obj) or
      (is_map(obj) and :instant in Map.get(obj, :types, []) and
         extract_face_burn_damage(
           Enum.map_join(Map.get(obj, :abilities, []), " ", &to_string(Map.get(&1, :text, "")))
         ) > 0)
  end

  defp end_step_value_ability?(obj, ab_id) do
    instant_draw_ability?(obj, ab_id) or
      (is_map(obj) and
         case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
           %{text: t} when is_binary(t) ->
             d = String.downcase(t)

             (String.contains?(d, "cycling") or String.contains?(d, "create ")) and
               not String.contains?(d, "only as a sorcery")

           _ ->
             false
         end)
  end

  defp own_main_tactical_cues(items, proj) do
    by_id = StateFormatter.index_objects(proj)
    hand = get_in(proj, [:players, proj.viewer_id, :hand]) || []

    has_pw_act? =
      Enum.any?(items, fn
        {{:activate_ability, oid, _}, _, _} ->
          :planeswalker in Map.get(Map.get(by_id, oid) || %{}, :types, [])

        _ ->
          false
      end)

    has_unequipped_or_free? =
      Enum.any?(items, fn
        {_act, api, _} ->
          String.contains?(api, "[currently unequipped]")

        _ ->
          false
      end) or
        Enum.any?(items, fn
          {{:cast_spell, oid, _}, _, _} -> zero_mana_permanent?(Map.get(by_id, oid))
          {{:cast_spell, oid}, _, _} -> zero_mana_permanent?(Map.get(by_id, oid))
          _ -> false
        end)

    holding_reactive? =
      Enum.any?(hand, fn card ->
        :instant in Map.get(card, :types, []) and
          Enum.any?(Map.get(card, :abilities, []), fn ab ->
            d = String.downcase(to_string(Map.get(ab, :text, "")))
            String.contains?(d, "counter target") or String.contains?(d, "destroy target")
          end)
      end)

    has_instant_draw_or_flash? =
      Enum.any?(items, fn
        {{:cast_spell, oid, _}, _, _} ->
          instant_draw_or_flash?(Map.get(by_id, oid))

        {{:cast_spell, oid}, _, _} ->
          instant_draw_or_flash?(Map.get(by_id, oid))

        {{:activate_ability, oid, ab_id}, _, _} ->
          instant_draw_ability?(Map.get(by_id, oid), ab_id)

        _ ->
          false
      end)

    land_objs =
      items
      |> Enum.flat_map(fn
        {{:play_land, oid}, _, _} -> [Map.get(by_id, oid)]
        {{:play_land, oid, _}, _, _} -> [Map.get(by_id, oid)]
        _ -> []
      end)
      |> Enum.reject(&is_nil/1)

    has_tap_and_untapped_lands? =
      Enum.any?(land_objs, &enters_tapped_land?/1) and
        Enum.any?(land_objs, &(not enters_tapped_land?(&1)))

    ""
    |> then(
      &if(has_tap_and_untapped_lands?,
        do:
          &1 <>
            " Play an untapped land if you need mana to cast a spell this turn; otherwise play an enters-tapped land now while your mana is free.",
        else: &1
      )
    )
    |> then(
      &if(has_pw_act?,
        do:
          &1 <>
            " Activate planeswalkers on your main phase (card-draw/selection loyalty abilities build strong advantage when the board is stable).",
        else: &1
      )
    )
    |> then(
      &if(has_unequipped_or_free?,
        do:
          &1 <>
            " Deploy {0}-cost permanents and equip unequipped Equipment before combat when safe.",
        else: &1
      )
    )
    |> then(
      &if(holding_reactive? and has_instant_draw_or_flash?,
        do:
          &1 <>
            " Prefer passing to hold up counters/removal and cast instant-speed draw or flash spells on the opponent's end step.",
        else: &1
      )
    )
  end

  defp enters_tapped_land?(obj) do
    Enum.any?(Map.get(obj, :abilities, []), fn ab ->
      d = String.downcase(to_string(Map.get(ab, :text, "")))
      String.contains?(d, "enters tapped") or String.contains?(d, "enters the battlefield tapped")
    end)
  end

  defp zero_mana_permanent?(%{types: types, mana_cost: cost}) when is_map(cost) do
    (:artifact in types or :creature in types) and
      Enum.all?(cost, fn {_k, v} -> not is_integer(v) or v == 0 end)
  end

  defp zero_mana_permanent?(_), do: false

  defp instant_draw_or_flash?(%{types: types, keywords: kws, abilities: abs}) do
    :flash in List.wrap(kws) or
      (:instant in List.wrap(types) and
         Enum.any?(List.wrap(abs), fn ab ->
           d = String.downcase(to_string(Map.get(ab, :text, "")))

           (String.contains?(d, "draw") or String.contains?(d, "look at the top") or
              String.contains?(d, "surveil")) and
             not String.contains?(d, "counter target") and
             not String.contains?(d, "damage")
         end))
  end

  defp instant_draw_or_flash?(_), do: false

  defp instant_draw_ability?(%{abilities: abs}, ab_id) when is_list(abs) do
    case Enum.find(abs, &(Map.get(&1, :id) == ab_id)) do
      %{text: t} when is_binary(t) ->
        d = String.downcase(t)

        String.contains?(d, "draw a card") and
          not String.contains?(d, "only as a sorcery") and
          not String.contains?(d, "sacrifice")

      _ ->
        false
    end
  end

  defp instant_draw_ability?(_, _), do: false

  # --- Divide Among Targets ---

  defp answer_divide_among_targets(proj, prompt, input, opts, ctx, fallback) do
    targets = Map.get(opts, :targets, [])
    total = Map.get(opts, :total, 0)

    cond do
      targets == [] or total <= 0 ->
        {%{}, nil, ctx}

      length(targets) == 1 ->
        {%{hd(targets) => total}, nil, ctx}

      length(targets) >= total ->
        {Map.new(Enum.take(targets, total), &{&1, 1}), nil, ctx}

      true ->
        splits = positive_splits(length(targets), total) |> Enum.take(16)

        items =
          Enum.map(splits, fn counts ->
            pairs = Enum.zip(targets, counts)
            div_map = Map.new(pairs)

            api =
              Enum.map_join(pairs, ", ", fn {t, n} ->
                "#{n} to #{describe_target(t, proj)}"
              end)

            pretty =
              Enum.map_join(pairs, ", ", fn {t, n} ->
                "#{n}→#{pretty_target(t, proj)}"
              end)

            {div_map, api, pretty}
          end)

        qspec = %{
          proj: proj,
          input: input,
          qkey: "divide",
          kind: :divide_among_targets,
          question: Map.get(prompt, :message) || "Divide #{total} among targets",
          instructions:
            "Choose how to divide #{total} among these targets (every target must receive at least 1)."
        }

        ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp positive_splits(1, total), do: [[total]]

  defp positive_splits(k, total) when k > 1 and total >= k do
    max_first = total - (k - 1)

    for first <- max_first..1//-1, rest <- positive_splits(k - 1, total - first) do
      [first | rest]
    end
  end

  defp positive_splits(_, _), do: []

  # --- Order Simultaneous Triggers ---

  defp answer_order_triggers(proj, input, opts, ctx, fallback) do
    ids = Map.get(opts, :trigger_ids, [])
    triggers = Map.get(opts, :triggers, [])

    if length(ids) <= 1 do
      {ids, nil, ctx}
    else
      by_id = Map.new(triggers, &{Map.get(&1, :id), &1})

      entries =
        Enum.map(ids, fn tid ->
          t = Map.get(by_id, tid, %{})
          src = Map.get(t, :source_name) || "Trigger ##{tid}"
          txt = Map.get(t, :text) || ""
          sig = {src, txt, Map.get(t, :modes)}
          label = if txt != "", do: "#{src} (#{String.slice(txt, 0, 80)})", else: src
          {tid, src, label, sig}
        end)

      unique_sigs = entries |> Enum.map(&elem(&1, 3)) |> Enum.uniq()

      cond do
        length(unique_sigs) <= 1 ->
          {ids, nil, ctx}

        length(entries) in 2..3 ->
          # Each permutation represents RESOLUTION order (first listed resolves FIRST).
          # Engine stacks in push order (last pushed resolves FIRST), so we reverse!
          perms =
            entries
            |> trigger_permutations()
            |> dedup_trigger_perms()

          if length(perms) <= 1 do
            {ids, nil, ctx}
          else
            items =
              Enum.map(perms, fn res_order ->
                push_ids = res_order |> Enum.map(&elem(&1, 0)) |> Enum.reverse()

                api =
                  "Resolve first -> last: " <> Enum.map_join(res_order, " THEN ", &elem(&1, 2))

                pretty = "Resolve: " <> Enum.map_join(res_order, " → ", &elem(&1, 1))
                {push_ids, api, pretty}
              end)

            qspec = %{
              proj: proj,
              input: input,
              qkey: "order_triggers",
              kind: :order_triggers,
              question: "Order simultaneous triggers",
              instructions:
                "Choose the order in which these simultaneous triggered abilities should RESOLVE (first listed resolves first)."
            }

            ask_choice(qspec, items, ctx, fallback)
          end

        true ->
          {ids, nil, ctx}
      end
    end
  end

  defp trigger_permutations([]), do: [[]]

  defp trigger_permutations(list) do
    for elem <- list, rest <- trigger_permutations(List.delete(list, elem)), do: [elem | rest]
  end

  defp dedup_trigger_perms(perms) do
    {kept_rev, _seen} =
      Enum.reduce(perms, {[], MapSet.new()}, fn perm, {acc, seen} ->
        sig = Enum.map(perm, &elem(&1, 3))

        if MapSet.member?(seen, sig),
          do: {acc, seen},
          else: {[perm | acc], MapSet.put(seen, sig)}
      end)

    Enum.reverse(kept_rev)
  end

  # --- Assign Combat Damage (Trample & Multi-Blocker) ---

  defp answer_assign_combat_damage(proj, input, opts, ctx, fallback) do
    attackers = Map.get(opts, :attackers, %{})

    if map_size(attackers) == 0 do
      {%{}, nil, ctx}
    else
      by_id = StateFormatter.index_objects(proj)

      {result_map, traces_rev, next_ctx} =
        attackers
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.reduce({%{}, [], ctx}, fn {aid, spec}, {acc, traces, c} ->
          plans = build_damage_plans(aid, spec, proj, by_id)

          case plans do
            [] ->
              {acc, traces, c}

            [{only_dist, _api, _pretty}] ->
              {Map.put(acc, aid, only_dist), traces, c}

            many ->
              a_label = StateFormatter.short_obj_label(Map.get(by_id, aid), aid)
              subject = pretty_obj_name(Map.get(by_id, aid), aid)

              qspec = %{
                proj: proj,
                input: input,
                qkey: "dmg_#{aid}",
                kind: :assign_combat_damage,
                question: "Assign combat damage for #{subject}",
                instructions:
                  "Choose how #{a_label} assigns its #{spec.power} combat damage. " <>
                    "Prefer assigning lethal to blockers and trampling excess damage to the opponent, or killing the highest-value blockers."
              }

              {dist, trace, c2} =
                ask_choice(qspec, many, c, fn c_fb ->
                  {fb_map, c3} = fallback.(c_fb)
                  {Map.get(fb_map, aid, elem(hd(many), 0)), c3}
                end)

              {Map.put(acc, aid, dist), [{subject, trace} | traces], c2}
          end
        end)

      trace =
        combine_traces(
          proj,
          next_ctx,
          :assign_combat_damage,
          "Assign combat damage",
          Enum.reverse(traces_rev)
        )

      {result_map, trace, next_ctx}
    end
  end

  defp build_damage_plans(_aid, spec, proj, by_id) do
    power = Map.get(spec, :power, 0)
    blockers = Map.get(spec, :blockers, [])
    trample? = Map.get(spec, :trample?, false) == true
    attack_target = Map.get(spec, :attack_target)
    lethal_map = Map.get(spec, :lethal, %{})

    cond do
      blockers == [] ->
        if attack_target,
          do: [{%{attack_target => power}, "Deal #{power} to target", "Deal #{power}"}],
          else: [{%{}, "No damage", "No damage"}]

      length(blockers) == 1 and trample? and not is_nil(attack_target) ->
        [b] = blockers
        l = min(Map.get(lethal_map, b, power), power)
        excess = max(power - l, 0)
        b_name = pretty_obj_name(Map.get(by_id, b), b)
        t_name = pretty_target(attack_target, proj)

        if excess > 0 do
          trample_dist = %{b => l, attack_target => excess}
          all_blk_dist = %{b => power, attack_target => 0}

          [
            {trample_dist,
             "Deal lethal (#{l}) to #{b_name} and trample #{excess} damage to #{t_name}",
             "#{l} to #{b_name}, trample #{excess}"},
            {all_blk_dist,
             "Deal all #{power} damage to #{b_name} (0 trample to #{t_name} — plays around toughness pump)",
             "All #{power} to #{b_name}"}
          ]
        else
          [
            {%{b => power, attack_target => 0}, "Deal #{power} to #{b_name}",
             "#{power} to #{b_name}"}
          ]
        end

      true ->
        build_multi_blocker_damage_plans(
          power,
          blockers,
          trample?,
          attack_target,
          lethal_map,
          proj,
          by_id
        )
    end
  end

  defp build_multi_blocker_damage_plans(
         power,
         blockers,
         trample?,
         attack_target,
         lethal_map,
         proj,
         by_id
       ) do
    # Enumerate distinct kill-priority orderings (cap at 6 for >=4 blockers)
    orderings =
      if length(blockers) <= 3 do
        trigger_permutations(blockers)
      else
        Enum.map(blockers, fn first -> [first | List.delete(blockers, first)] end) |> Enum.take(6)
      end

    raw_dists =
      Enum.map(orderings, fn order ->
        greedy_damage_dist(order, power, lethal_map, trample?, attack_target)
      end)

    # Deduplicate identical distributions
    {unique_dists_rev, _seen} =
      Enum.reduce(raw_dists, {[], MapSet.new()}, fn dist, {acc, seen} ->
        if MapSet.member?(seen, dist),
          do: {acc, seen},
          else: {[dist | acc], MapSet.put(seen, dist)}
      end)

    unique_dists_rev
    |> Enum.reverse()
    |> Enum.map(fn dist ->
      {api, pretty} = format_damage_dist(dist, blockers, attack_target, lethal_map, proj, by_id)
      {dist, api, pretty}
    end)
  end

  defp greedy_damage_dist(order, power, lethal_map, trample?, attack_target) do
    base = Map.new(order, &{&1, 0})

    base =
      if trample? and not is_nil(attack_target), do: Map.put(base, attack_target, 0), else: base

    {dist, rem_pwr} =
      Enum.reduce(order, {base, power}, fn bid, {acc, rem_p} ->
        if rem_p <= 0 do
          {acc, 0}
        else
          need = Map.get(lethal_map, bid, rem_p)
          assign = min(rem_p, need)
          {Map.put(acc, bid, assign), rem_p - assign}
        end
      end)

    cond do
      rem_pwr <= 0 ->
        dist

      trample? and not is_nil(attack_target) ->
        Map.put(dist, attack_target, rem_pwr)

      true ->
        first = hd(order)
        Map.update!(dist, first, &(&1 + rem_pwr))
    end
  end

  defp format_damage_dist(dist, blockers, attack_target, lethal_map, proj, by_id) do
    blk_parts =
      Enum.map(blockers, fn bid ->
        dmg = Map.get(dist, bid, 0)
        lethal = Map.get(lethal_map, bid, 1)
        name = pretty_obj_name(Map.get(by_id, bid), bid)
        tag = if dmg >= lethal, do: " (lethal)", else: ""
        {"#{dmg} to #{name}#{tag}", "#{dmg}→#{name}"}
      end)

    trample_amt = if attack_target, do: Map.get(dist, attack_target, 0), else: 0

    parts =
      if trample_amt > 0 do
        t_name = pretty_target(attack_target, proj)
        blk_parts ++ [{"trample #{trample_amt} to #{t_name}", "trample #{trample_amt}"}]
      else
        blk_parts
      end

    api = "Assign damage: " <> Enum.map_join(parts, ", ", &elem(&1, 0))
    pretty = Enum.map_join(parts, ", ", &elem(&1, 1))
    {api, pretty}
  end

  defp answer_choose_modes(proj, input, opts, ctx, fallback) do
    legal = Map.get(opts, :legal_modes, [])
    modes = Map.get(opts, :modes, [])
    min_m = Map.get(opts, :min, 1)
    max_m = Map.get(opts, :max, min_m)
    allow_repeat? = Map.get(opts, :allow_repeat?, false) == true
    tactical? = Map.get(ctx, :tactical_hints?, true)

    mode_map =
      Map.new(modes, &{&1.id, Map.get(&1, :text) || Map.get(&1, :label) || inspect(&1)})

    cond do
      legal == [] or not is_integer(min_m) or not is_integer(max_m) or min_m > max_m ->
        fallback_with_trace(proj, :modes, "Choose modes", ctx, fallback)

      min_m == 1 and max_m == 1 ->
        items =
          Enum.map(legal, fn mid ->
            raw_lbl = Map.get(mode_map, mid, "Mode #{mid}")
            api_lbl = if tactical?, do: annotate_mode_text(raw_lbl, proj), else: raw_lbl
            {mid, api_lbl, raw_lbl}
          end)

        qspec = %{
          proj: proj,
          input: input,
          qkey: "mode",
          kind: :modes,
          question: "Choose mode",
          instructions:
            "Which mode is best? Prefer killing opponent creatures or dealing lethal damage over low-impact life gain or postcombat pumps."
        }

        {picked, trace, ctx} =
          ask_choice(qspec, items, ctx, fn c ->
            {[h | _], c2} = fallback.(c)
            {h, c2}
          end)

        {[picked], trace, ctx}

      true ->
        case mode_combinations(legal, min_m, max_m, allow_repeat?, 24) do
          [only] ->
            {only, nil, ctx}

          [_ | _] = combos ->
            items =
              Enum.map(combos, fn chosen_ids ->
                {api_lbl, raw_lbl} =
                  format_mode_combination(chosen_ids, mode_map, proj, tactical?)

                {chosen_ids, api_lbl, raw_lbl}
              end)

            repeat_note =
              if allow_repeat?, do: " (you may choose the same mode more than once)", else: ""

            count_note =
              if min_m == max_m, do: "#{min_m} modes", else: "#{min_m}-#{max_m} modes"

            qspec = %{
              proj: proj,
              input: input,
              qkey: "modes",
              kind: :modes,
              question: "Choose #{count_note}",
              instructions:
                "Choose #{count_note}#{repeat_note}. Prefer killing opponent creatures, card advantage, or lethal damage."
            }

            ask_choice(qspec, items, ctx, fallback)

          _ ->
            fallback_with_trace(proj, :modes, "Choose modes", ctx, fallback)
        end
    end
  end

  defp mode_combinations(legal, min_m, max_m, allow_repeat?, limit) do
    m = length(legal)

    total =
      Enum.reduce(min_m..max_m, 0, fn k, acc ->
        n =
          if allow_repeat?,
            do: combinations_with_replacement_count(m, k),
            else: binomial_count(m, k)

        acc + n
      end)

    cond do
      total == 0 ->
        []

      total > limit ->
        :too_many

      true ->
        Enum.flat_map(min_m..max_m, fn k ->
          if allow_repeat?,
            do: do_combos_with_replacement(legal, k),
            else: do_combos_without_replacement(legal, k)
        end)
    end
  end

  defp format_mode_combination(chosen_ids, mode_map, proj, tactical?) do
    grouped =
      chosen_ids
      |> Enum.reduce({%{}, []}, fn mid, {counts, order} ->
        if Map.has_key?(counts, mid),
          do: {Map.update!(counts, mid, &(&1 + 1)), order},
          else: {Map.put(counts, mid, 1), [mid | order]}
      end)
      |> then(fn {counts, order_rev} ->
        order_rev |> Enum.reverse() |> Enum.map(&{&1, Map.fetch!(counts, &1)})
      end)

    api =
      Enum.map_join(grouped, " + ", fn {mid, n} ->
        raw = Map.get(mode_map, mid, "Mode #{mid}")
        txt = if tactical?, do: annotate_mode_text(raw, proj), else: raw
        if n > 1, do: "#{n}x #{txt}", else: txt
      end)

    pretty =
      Enum.map_join(grouped, " + ", fn {mid, n} ->
        raw = Map.get(mode_map, mid, "Mode #{mid}")
        if n > 1, do: "#{n}x #{raw}", else: raw
      end)

    {api, pretty}
  end

  defp combinations_with_replacement_count(m, k) when m > 0 and k >= 0,
    do: binomial_count(m + k - 1, k)

  defp combinations_with_replacement_count(_, _), do: 0

  defp binomial_count(_n, 0), do: 1
  defp binomial_count(n, k) when k < 0 or k > n, do: 0

  defp binomial_count(n, k) do
    k = min(k, n - k)
    Enum.reduce(1..k, 1, fn i, acc -> div(acc * (n - k + i), i) end)
  end

  defp do_combos_with_replacement(_list, 0), do: [[]]
  defp do_combos_with_replacement([], _k), do: []

  defp do_combos_with_replacement([h | t] = list, k) do
    for(rest <- do_combos_with_replacement(list, k - 1), do: [h | rest]) ++
      do_combos_with_replacement(t, k)
  end

  defp do_combos_without_replacement(_list, 0), do: [[]]
  defp do_combos_without_replacement([], _k), do: []

  defp do_combos_without_replacement([h | t], k) do
    for(rest <- do_combos_without_replacement(t, k - 1), do: [h | rest]) ++
      do_combos_without_replacement(t, k)
  end

  defp annotate_mode_text(raw_lbl, proj) when is_binary(raw_lbl) do
    down = String.downcase(raw_lbl)
    me = proj.viewer_id
    opp_id = Enum.find(Map.get(proj, :turn_order, []), &(&1 != me))
    my_life = get_in(proj, [:players, me, :life])
    opp_life = if opp_id, do: get_in(proj, [:players, opp_id, :life]), else: nil

    opp_creatures =
      proj
      |> Map.get(:battlefield, [])
      |> Enum.filter(
        &(&1.controller_id != me and :creature in List.wrap(Map.get(&1, :types, [])))
      )

    extra =
      cond do
        match = Regex.run(~r/gets -\d+\/-(\d+)/, down) ->
          [_, mt_str] = match
          {mt, _} = Integer.parse(mt_str)

          killable =
            Enum.filter(opp_creatures, fn c ->
              is_integer(c.toughness) and
                max(c.toughness - Map.get(c, :damage_marked, 0), 0) <= mt
            end)

          cond do
            killable != [] ->
              names =
                killable
                |> Enum.take(3)
                |> Enum.map_join(", ", &"#{&1.name || "Face-down"} (#{&1.power}/#{&1.toughness})")

              " [KILLS opp creature(s): #{names}!]"

            opp_creatures == [] ->
              " [CAUTION: opponent has no creatures!]"

            true ->
              ""
          end

        Regex.match?(~r/(?:equipped creature gets|creatures you control get) \+\d+\/\+\d+/, down) ->
          cond do
            Map.get(proj, :phase) in [:postcombat_main, :ending] ->
              " [CAUTION: postcombat — won't deal combat damage this turn!]"

            Map.get(proj, :phase) == :combat ->
              " [combat pump]"

            true ->
              ""
          end

        match = Regex.run(~r/you gain (\d+) life/, down) ->
          [_, n_str] = match
          {n, _} = Integer.parse(n_str)

          cond do
            is_integer(my_life) and my_life <= 8 ->
              " [stabilizes low life (#{my_life} -> #{my_life + n})]"

            is_integer(my_life) and my_life >= 16 and opp_creatures != [] ->
              " [low urgency at #{my_life} life]"

            true ->
              ""
          end

        match =
            Regex.run(
              ~r/deals (\d+) damage to (?:any target|target opponent|target player|each opponent)/,
              down
            ) ->
          [_, n_str] = match
          {n, _} = Integer.parse(n_str)

          if is_integer(opp_life) and opp_life > 0 and n >= opp_life,
            do: " [LETHAL — kills opponent at #{opp_life} life!]",
            else: ""

        match = Regex.run(~r/destroy target creature with toughness (\d+) or greater/, down) ->
          [_, n_str] = match
          {n, _} = Integer.parse(n_str)

          targets = Enum.filter(opp_creatures, &(is_integer(&1.toughness) and &1.toughness >= n))

          if targets != [] do
            names =
              targets
              |> Enum.take(3)
              |> Enum.map_join(", ", &"#{&1.name || "Face-down"} (#{&1.power}/#{&1.toughness})")

            " [KILLS opp: #{names}!]"
          else
            " [no opponent targets]"
          end

        match = Regex.run(~r/exile target creature with power (\d+) or greater/, down) ->
          [_, n_str] = match
          {n, _} = Integer.parse(n_str)

          targets = Enum.filter(opp_creatures, &(is_integer(&1.power) and &1.power >= n))

          if targets != [] do
            names =
              targets
              |> Enum.take(3)
              |> Enum.map_join(", ", &"#{&1.name || "Face-down"} (#{&1.power}/#{&1.toughness})")

            " [EXILES opp: #{names}!]"
          else
            " [no opponent targets]"
          end

        Regex.match?(~r/distribute .*?\+1\/\+1 counter/, down) ->
          my_creatures =
            proj
            |> Map.get(:battlefield, [])
            |> Enum.filter(
              &(&1.controller_id == me and :creature in List.wrap(Map.get(&1, :types, [])))
            )

          cond do
            my_creatures == [] ->
              " [CAUTION: you have NO creatures — would buff opponent's creature!]"

            Enum.all?(my_creatures, &(:defender in Map.get(&1, :keywords, []))) ->
              " [NOTE: you only control Defender creature(s)]"

            true ->
              ""
          end

        Regex.match?(~r/you draw (?:two|three|\d+) cards/, down) ->
          if not is_integer(my_life) or my_life > 5,
            do: " [strong card advantage]",
            else: ""

        true ->
          ""
      end

    raw_lbl <> extra
  end

  defp annotate_mode_text(raw_lbl, _proj), do: raw_lbl

  defp answer_search_library(proj, prompt, opts, input, ctx, fallback) do
    raw_cands = Map.get(opts, :candidates, [])

    lib_by_id =
      opts |> Map.get(:library, []) |> Enum.filter(&is_map/1) |> Map.new(&{&1.object_id, &1})

    candidates =
      Enum.map(raw_cands, fn
        %{object_id: _} = c -> c
        oid when is_integer(oid) -> Map.get(lib_by_id, oid, oid)
        other -> other
      end)

    max_c = Map.get(opts, :max, 1)
    desc = Map.get(opts, :description) || Map.get(prompt, :message) || "Search library"
    deduped = ActionDedup.dedup_cards(candidates, proj)

    cond do
      candidates == [] or max_c == 0 ->
        {[], nil, ctx}

      length(deduped) == 1 ->
        {candidates |> Enum.take(max_c) |> Enum.map(&card_id/1), nil, ctx}

      true ->
        items =
          deduped
          |> Enum.take(@max_choice_options)
          |> Enum.map(fn {c, n} ->
            {card_id(c), describe_card_with_count(c, n, proj), pretty_card(c, proj)}
          end)

        qspec = %{
          proj: proj,
          input: input,
          qkey: "search",
          kind: :search_library,
          question: desc,
          instructions: "Which card should you search your library for (#{desc})?"
        }

        {picked, trace, ctx} =
          ask_choice(qspec, items, ctx, &unwrap_first_fallback(&1, fallback, items))

        {[picked], trace, ctx}
    end
  end

  defp answer_choose_keep_per_type(proj, prompt, opts, input, ctx, fallback) do
    types = Map.get(opts, :types, [])
    cbt = Map.get(opts, :candidates_by_type, %{})

    info = %{
      proj: proj,
      input: input,
      msg: Map.get(prompt, :message) || "Choose permanents to keep"
    }

    {chosen_map, traces_rev, next_ctx} =
      Enum.reduce(types, {%{}, [], ctx}, fn type, {acc, traces, c} ->
        cands = Map.get(cbt, type, [])
        pick_keep_for_type(type, cands, info, {acc, traces, c}, fallback)
      end)

    trace =
      combine_traces(
        proj,
        next_ctx,
        :choose_keep_per_type,
        info.msg,
        Enum.reverse(traces_rev)
      )

    {chosen_map, trace, next_ctx}
  end

  defp pick_keep_for_type(_type, [], _info, state, _fallback), do: state

  defp pick_keep_for_type(type, [only], _info, {acc, traces, ctx}, _fallback) do
    {Map.put(acc, type, card_id(only)), traces, ctx}
  end

  defp pick_keep_for_type(type, cands, info, {acc, traces, ctx}, fallback) do
    proj = info.proj

    items =
      cands
      |> ActionDedup.dedup_cards(proj)
      |> Enum.map(fn {c, n} ->
        {card_id(c), "Keep #{describe_card_with_count(c, n, proj)}",
         "Keep #{pretty_card(c, proj)}"}
      end)

    qspec = %{
      proj: proj,
      input: info.input,
      qkey: "keep_#{type}",
      kind: :choose_keep_per_type,
      question: "#{info.msg} (#{type})",
      instructions: "Which #{type} should you KEEP (all others of this type will be sacrificed)?"
    }

    {picked, trace, next_ctx} =
      ask_choice(qspec, items, ctx, fn c ->
        {map_ans, c2} = fallback.(c)
        {Map.get(map_ans, type, card_id(hd(cands))), c2}
      end)

    {Map.put(acc, type, picked), [{to_string(type), trace} | traces], next_ctx}
  end

  defp answer_discard(kind, proj, prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :hand) || Map.get(opts, :cards, [])
    count = Map.get(opts, :count, 1)
    optional? = Map.get(opts, :optional?, false)
    question = "Discard #{count} card#{plural(count)}"

    if optional? do
      qspec = %{
        proj: proj,
        input: input,
        qkey: "opt_discard",
        kind: kind,
        question: "#{question} (optional)?",
        instructions:
          "Should you discard #{count} card#{plural(count)} for: #{Map.get(prompt, :message, question)}?",
        labels: {"Discard", "Decline"}
      }

      {do_it?, noul_trace, ctx} =
        ask_noul(qspec, ctx, fn c ->
          {ans, c2} = fallback.(c)
          {ans != [], c2}
        end)

      if do_it? do
        {picked, pick_trace, ctx2} =
          pick_discards(kind, proj, input, cards, count, question, ctx, fallback)

        trace =
          combine_traces(proj, ctx2, kind, question, [
            {qspec.question, noul_trace},
            {question, pick_trace}
          ])

        {picked, trace, ctx2}
      else
        {[], noul_trace, ctx}
      end
    else
      pick_discards(kind, proj, input, cards, count, question, ctx, fallback)
    end
  end

  defp pick_discards(kind, proj, input, cards, count, question, ctx, fallback) do
    reanim_hint =
      if Map.get(ctx, :tactical_hints?, true) and has_reanimation_synergy?(proj, ctx),
        do:
          " Note: you have graveyard reanimation in your deck — discarding expensive uncastable creatures to the graveyard can set up reanimation!",
        else: ""

    answer_card_selection(
      %{
        proj: proj,
        input: input,
        kind: kind,
        qkey: "discard",
        question: question,
        single_instructions:
          "Which card should you DISCARD? Pick the least useful, redundant, or hardest-to-cast card in your hand." <>
            reanim_hint,
        score_instructions:
          "How strongly should you DISCARD this card? (Higher = least valuable / best to discard)" <>
            reanim_hint,
        verb: "Discard"
      },
      cards,
      {count, count},
      ctx,
      fallback
    )
  end

  defp has_reanimation_synergy?(proj, ctx) do
    hand = get_in(proj, [:players, proj.viewer_id, :hand]) || []

    hand_has? =
      Enum.any?(hand, fn c ->
        Enum.any?(Map.get(c, :abilities, []), fn ab ->
          d = String.downcase(to_string(Map.get(ab, :text, "")))
          String.contains?(d, "from your graveyard to the battlefield")
        end)
      end)

    hand_has? or
      (is_map(ctx.card_store) and
         Enum.any?(Map.get(ctx, :deck_card_names, []), fn name ->
           case Preme.CardStore.fetch_by_name(ctx.card_store, name) do
             {:ok, %{oracle_text: txt}} when is_binary(txt) ->
               d = String.downcase(txt)

               String.contains?(d, "creature card from your graveyard to the battlefield") or
                 String.contains?(d, "from a graveyard to the battlefield")

             _ ->
               false
           end
         end))
  end

  defp answer_choose_objects(proj, prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :candidates) || Map.get(opts, :cards, [])
    min_c = Map.get(opts, :min, 1)
    max_c = Map.get(opts, :max, min_c)
    desc = Map.get(opts, :description) || Map.get(prompt, :message) || "Choose card"
    enriched_input = append_revealed_hand(input, Map.get(opts, :revealed_hand), proj)
    {single_inst, score_inst, verb} = choose_objects_prompts(desc)

    answer_card_selection(
      %{
        proj: proj,
        input: enriched_input,
        kind: :choose_objects,
        qkey: "choose_obj",
        question: desc,
        single_instructions: single_inst,
        score_instructions: score_inst,
        verb: verb
      },
      cards,
      {min_c, max_c},
      ctx,
      fallback
    )
  end

  defp choose_objects_prompts(desc) do
    down = String.downcase(to_string(desc))

    if String.contains?(down, "put on top of your library") or
         String.contains?(down, "put on the bottom of your library") do
      {
        "Which card should LEAVE your hand to go back onto your library (#{desc})? Pick your LEAST useful or redundant card (excess land or dead spell) so you keep your best playable cards in hand.",
        "These chosen cards LEAVE your hand and go back onto your library (#{desc}). Score your LEAST useful or redundant cards in hand HIGHEST (excess lands, uncastable or dead situational cards) so you keep your strongest playable spells in hand! (Higher = put back onto library)",
        "Put back"
      }
    else
      {
        "Which card should you choose for: #{desc}? Pick the highest-impact card for the current board and matchup (if choosing an opponent's card to discard, take their biggest threat or answer).",
        "How strongly should you choose this card for: #{desc}?",
        "Choose"
      }
    end
  end

  defp answer_sacrifice_or_cost_objects(kind, proj, prompt, opts, input, ctx, fallback) do
    cands = Map.get(opts, :candidates, [])
    mode = Map.get(opts, :mode)

    if mode == :min_total_power do
      desc = Map.get(prompt, :message) || format_kind(kind)
      fallback_with_trace(proj, kind, desc, ctx, fallback)
    else
      min_k = Map.get(opts, :count) || Map.get(opts, :min, 1)
      max_k = Map.get(opts, :count) || Map.get(opts, :max, min_k)
      optional? = Map.get(opts, :optional?, false)
      cost_kind = Map.get(opts, :cost_kind, :sacrifice)
      desc = Map.get(prompt, :message) || "Sacrifice #{min_k} permanent#{plural(min_k)}"

      if optional? do
        ask_optional_cost_objects(
          %{
            kind: kind,
            proj: proj,
            input: input,
            cands: cands,
            bounds: {min_k, max_k},
            cost_kind: cost_kind,
            desc: desc
          },
          ctx,
          fallback
        )
      else
        run_cost_object_pick(kind, proj, input, cands, {min_k, max_k}, desc, ctx, fallback)
      end
    end
  end

  defp ask_optional_cost_objects(spec, ctx, fallback) do
    qspec = %{
      proj: spec.proj,
      input: spec.input,
      qkey: "opt_sac",
      kind: spec.kind,
      question: spec.desc,
      instructions: "Should you #{spec.cost_kind} for this optional effect: #{spec.desc}?",
      labels: {"Yes", "No"}
    }

    {do_it?, noul_trace, ctx} =
      ask_noul(qspec, ctx, fn c ->
        {ans, c2} = fallback.(c)
        {ans != [], c2}
      end)

    if do_it? do
      {picked, pick_trace, ctx2} =
        run_cost_object_pick(
          spec.kind,
          spec.proj,
          spec.input,
          spec.cands,
          spec.bounds,
          spec.desc,
          ctx,
          fallback
        )

      trace =
        combine_traces(spec.proj, ctx2, spec.kind, spec.desc, [
          {qspec.question, noul_trace},
          {spec.desc, pick_trace}
        ])

      {picked, trace, ctx2}
    else
      {[], noul_trace, ctx}
    end
  end

  defp run_cost_object_pick(kind, proj, input, cands, bounds, desc, ctx, fallback) do
    answer_card_selection(
      %{
        proj: proj,
        input: input,
        kind: kind,
        qkey: "sac_obj",
        question: desc,
        single_instructions:
          "Which permanent/card should you sacrifice or use to pay this cost (#{desc})? Prefer sacrificing the most expendable object (tokens, 0-mana artifacts, tapped/surplus lands) while keeping key threats.",
        score_instructions:
          "How expendable is this permanent to sacrifice/pay for (#{desc})? (Higher = sacrifice it)",
        verb: "Sacrifice"
      },
      cands,
      bounds,
      ctx,
      fallback
    )
  end

  defp answer_choose_hybrid(proj, prompt, opts, input, ctx, fallback) do
    alts = Map.get(opts, :alternatives, [])

    case alts do
      [] ->
        fallback_with_trace(proj, :choose_hybrid, "Choose hybrid mana", ctx, fallback)

      [only] ->
        {only, nil, ctx}

      many ->
        items =
          Enum.map(many, fn alt ->
            lbl = format_hybrid_alt(alt)
            {alt, "Pay #{lbl}", "Pay #{lbl}"}
          end)

        qspec = %{
          proj: proj,
          input: input,
          qkey: "hybrid",
          kind: :choose_hybrid,
          question: Map.get(prompt, :message) || "Choose hybrid mana",
          instructions:
            "Which mana combination should you pay? Prefer a combination that preserves mana colors needed for other spells in your hand."
        }

        ask_choice(qspec, items, ctx, fallback)
    end
  end

  defp answer_order_library_cards(proj, prompt, opts, input, ctx, fallback) do
    cards = Map.get(opts, :cards, [])
    dest = Map.get(opts, :destination)

    if length(cards) <= 1 or dest == :bottom_any_order do
      {Enum.map(cards, &card_id/1), nil, ctx}
    else
      order_top_library_cards(proj, prompt, cards, input, ctx, fallback)
    end
  end

  defp order_top_library_cards(proj, prompt, cards, input, ctx, fallback) do
    case CoordinatedDecision.plan_top_order(cards, proj) do
      {:joint, items} ->
        qspec = %{
          proj: proj,
          input: input,
          qkey: "order_lib",
          kind: :order_library_cards,
          question: Map.get(prompt, :message) || "Order top of library",
          instructions:
            "Choose the exact top-to-bottom draw order for these cards on top of your library (first listed is drawn next)."
        }

        ask_choice(qspec, items, ctx, fallback)

      :score ->
        rank_by_score(
          %{
            proj: proj,
            input: input,
            kind: :order_library_cards,
            question: Map.get(prompt, :message) || "Order top of library",
            instructions: "How soon do you want to draw this card (higher = closer to TOP)?"
          },
          cards,
          ctx,
          fallback
        )
    end
  end

  defp answer_card_selection(_spec, [], _bounds, ctx, _fallback), do: {[], nil, ctx}

  defp answer_card_selection(spec, cards, {min_k, max_k}, ctx, fallback) do
    cond do
      length(cards) <= min_k ->
        {Enum.map(cards, &card_id/1), nil, ctx}

      max_k == 1 and min_k in [0, 1] ->
        answer_single_card_choice(spec, cards, min_k == 0, ctx, fallback)

      min_k == max_k and min_k in 2..3 ->
        answer_sequential_card_choices(spec, cards, min_k, ctx, fallback)

      true ->
        score_spec = %{
          proj: spec.proj,
          input: spec.input,
          kind: spec.kind,
          question: spec.question,
          instructions: spec.score_instructions,
          verb: Map.get(spec, :verb, "Choose")
        }

        pick_k_by_score(score_spec, cards, {min_k, max_k}, ctx, fallback)
    end
  end

  defp answer_sequential_card_choices(spec, cards, count, ctx, fallback) do
    proj = spec.proj
    verb = Map.get(spec, :verb, "Choose")

    init = {:ok, [], [], cards, [], %{latency_ms: 0, input_tokens: 0, prompt_requests: []}, ctx}

    result =
      Enum.reduce_while(1..count, init, fn step_idx,
                                           {:ok, chosen_ids, chosen_names, remaining, subs_rev,
                                            meta_acc, c} ->
        deduped = ActionDedup.dedup_cards(remaining, proj)

        case deduped do
          [{only, _}] ->
            oid = card_id(only)
            name = pretty_card(only, proj)
            next_rem = Enum.reject(remaining, &(card_id(&1) == oid))

            {:cont,
             {:ok, chosen_ids ++ [oid], chosen_names ++ [name], next_rem, subs_rev, meta_acc, c}}

          many ->
            step_input = append_committed(spec.input, "CARDS", chosen_names)

            step_inst =
              "#{spec.single_instructions} (Pick ##{step_idx} of #{count}.)"

            raw_opts =
              many
              |> Enum.take(@max_choice_options)
              |> Enum.map(fn {card_obj, n} ->
                desc = describe_selection_card(spec, card_obj, n, remaining, proj, c)
                {card_id(card_obj), desc, "#{verb} #{pretty_card(card_obj, proj)}"}
              end)

            case run_single_combat_step(
                   proj,
                   spec.kind,
                   step_input,
                   "#{spec.qkey}_#{step_idx}",
                   step_inst,
                   "Pick ##{step_idx} of #{count}",
                   verb,
                   raw_opts,
                   c
                 ) do
              {:ok, picked_oid, sub, call_meta, c2} ->
                picked_obj = Enum.find(remaining, &(card_id(&1) == picked_oid))
                picked_name = pretty_card(picked_obj || picked_oid, proj)
                next_rem = Enum.reject(remaining, &(card_id(&1) == picked_oid))

                {:cont,
                 {:ok, chosen_ids ++ [picked_oid], chosen_names ++ [picked_name], next_rem,
                  [sub | subs_rev], merge_call_meta(meta_acc, call_meta), c2}}

              {:error, reason, err_meta, c2} ->
                {:halt,
                 {:error, reason, "Pick ##{step_idx} of #{count}", "#{spec.qkey}_#{step_idx}",
                  subs_rev, merge_call_meta(meta_acc, err_meta), c2}}
            end
        end
      end)

    case result do
      {:ok, chosen_ids, chosen_names, _rem, subs_rev, call_meta, c2} ->
        headline = "#{verb} " <> Enum.join(chosen_names, ", ")

        trace =
          base_trace(proj, c2, spec.kind, headline, spec.question, :probability, call_meta)
          |> Map.put(:sub_decisions, Enum.reverse(subs_rev))

        {chosen_ids, trace, c2}

      {:error, reason, failed_subject, failed_qkey, subs_rev, call_meta, c2} ->
        {ans, c3} = fallback.(c2)

        trace =
          build_sequential_fallback_trace(
            proj,
            c3,
            spec.kind,
            spec.question,
            failed_subject,
            failed_qkey,
            subs_rev,
            call_meta,
            reason
          )

        {ans, trace, c3}
    end
  end

  defp answer_single_card_choice(spec, cards, allow_none?, ctx, fallback) do
    proj = spec.proj
    verb = Map.get(spec, :verb, "Choose")

    card_items =
      cards
      |> ActionDedup.dedup_cards(proj)
      |> Enum.take(@max_choice_options)
      |> Enum.map(fn {c, n} ->
        desc = describe_selection_card(spec, c, n, cards, proj, ctx)
        {card_id(c), desc, "#{verb} #{pretty_card(c, proj)}"}
      end)

    items =
      if allow_none?,
        do: [{:none, "Choose nothing", "Choose nothing"} | card_items],
        else: card_items

    qspec = %{
      proj: proj,
      input: spec.input,
      qkey: spec.qkey,
      kind: spec.kind,
      question: spec.question,
      instructions: spec.single_instructions
    }

    {picked, trace, ctx} =
      ask_choice(qspec, items, ctx, fn c ->
        case fallback.(c) do
          {[], c2} -> {:none, c2}
          {[h | _], c2} -> {h, c2}
          {other, c2} -> {other, c2}
        end
      end)

    ans = if picked == :none, do: [], else: [picked]
    {ans, trace, ctx}
  end

  defp answer_scry_or_surveil(_proj, _input, [], %{keys: {yk, nk}}, ctx, _fallback) do
    {%{yk => [], nk => []}, nil, ctx}
  end

  defp answer_scry_or_surveil(
         proj,
         input,
         cards,
         %{kind: kind, question: question, keys: {yk, nk} = keys, labels: {yl, nl} = labels},
         ctx,
         fallback
       ) do
    case CoordinatedDecision.plan_scry_or_surveil(cards, proj, keys, labels) do
      {:single, only} ->
        name = pretty_card(only, proj)
        oid = card_id(only)
        tactical? = Map.get(ctx, :tactical_hints?, true)

        {keep?, trace, ctx} =
          if tactical? do
            {top_hint, other_hint} = single_scry_hints(only, kind, proj, ctx)
            top_api = "Keep on TOP (draw it next): #{describe_card(only, proj)}#{top_hint}"

            other_api =
              if kind == :surveil do
                "Put into GRAVEYARD: #{name}#{other_hint}"
              else
                "Put on BOTTOM (skip it and draw a different card)#{other_hint}"
              end

            items = [{true, top_api, yl}, {false, other_api, nl}]

            qspec = %{
              proj: proj,
              input: input,
              qkey: to_string(kind),
              kind: kind,
              question: "#{question}: #{name}",
              instructions:
                "Do you want to draw #{name} next (keep on #{yl}) or skip it (put on #{nl})? Keep lands when you need land drops and keep impactful castable spells; put excess late lands or dead cards on #{nl}."
            }

            ask_choice(qspec, items, ctx, fn c ->
              {ans, c2} = fallback.(c)
              {oid in Map.get(ans, yk, []), c2}
            end)
          else
            qspec = %{
              proj: proj,
              input: input,
              qkey: to_string(kind),
              kind: kind,
              question: "#{question}: #{name}",
              instructions:
                "Keep #{describe_card(only, proj)} on TOP of your library? (YES = #{yl}, NO = #{nl})",
              labels: {yl, nl}
            }

            ask_noul(qspec, ctx, fn c ->
              {ans, c2} = fallback.(c)
              {oid in Map.get(ans, yk, []), c2}
            end)
          end

        dest = if keep?, do: yl, else: nl
        result = if keep?, do: %{yk => [oid], nk => []}, else: %{yk => [], nk => [oid]}
        outcomes = [%{object_id: oid, name: name, dest: dest, order: if(keep?, do: 1, else: nil)}]
        {result, Map.put(trace, :card_outcomes, outcomes), ctx}

      {:joint, plans} ->
        outcome_by_result = Map.new(plans, fn {res, _api, _pretty, outs} -> {res, outs} end)
        items = Enum.map(plans, fn {res, api, pretty, _outs} -> {res, api, pretty} end)

        qspec = %{
          proj: proj,
          input: input,
          qkey: to_string(kind),
          kind: kind,
          question: question,
          instructions:
            "Choose the best coordinated #{kind} plan (which cards stay on #{yl} and in what draw order vs #{nl})."
        }

        {chosen, trace, ctx} = ask_choice(qspec, items, ctx, fallback)
        outcomes = Map.get(outcome_by_result, chosen, [])
        tagged = if is_map(trace), do: Map.put(trace, :card_outcomes, outcomes), else: trace
        {chosen, tagged, ctx}

      {:partition, many} ->
        qspec = %{
          proj: proj,
          input: input,
          kind: kind,
          question: question,
          keys: keys,
          labels: labels,
          instructions: "Keep this card on TOP of your library? (YES = #{yl}, NO = #{nl})"
        }

        answer_partition(qspec, many, ctx, fallback)
    end
  end

  defp append_earlier_choices(input, choices, _proj)
       when not is_list(choices) or choices == [],
       do: input

  defp append_earlier_choices(input, choices, proj) do
    lines =
      Enum.map_join(choices, "\n  ", fn
        %{player_id: pid, choice: choice} ->
          "#{pid}: #{format_earlier_choice(choice, proj)}"

        other ->
          inspect(other)
      end)

    input <> "\n\nEARLIER PUBLIC CHOICES:\n  " <> lines
  end

  defp format_earlier_choice(true, _proj), do: "yes"
  defp format_earlier_choice(false, _proj), do: "no"
  defp format_earlier_choice([], _proj), do: "none"

  defp format_earlier_choice(oids, proj) when is_list(oids) do
    Enum.map_join(oids, ", ", &pretty_card(&1, proj))
  end

  defp format_earlier_choice(%{object_id: oid, position: pos}, proj) do
    "#{pretty_card(oid, proj)} -> #{pos}"
  end

  defp format_earlier_choice(%{victim_id: v_pid, object_id: oid}, proj) do
    "#{pretty_card(oid, proj)} from #{v_pid}'s hand"
  end

  defp format_earlier_choice(%{option: opt, objects: oids}, proj) when is_list(oids) do
    "#{opt} (#{Enum.map_join(oids, ", ", &pretty_card(&1, proj))})"
  end

  defp format_earlier_choice(%{option: opt}, _proj), do: to_string(opt)

  defp format_earlier_choice(map, _proj) when is_map(map) and map_size(map) == 0, do: "none"

  defp format_earlier_choice(map, proj) when is_map(map) do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{pretty_card(v, proj)}" end)
  end

  defp format_earlier_choice(other, _proj), do: inspect(other)

  defp append_revealed_hand(input, hand, _proj) when not is_list(hand) or hand == [], do: input

  defp append_revealed_hand(input, hand, proj) do
    cards_str = Enum.map_join(hand, "\n  ", &describe_card(&1, proj))
    input <> "\n\nREVEALED OPPONENT HAND:\n  " <> cards_str
  end

  defp format_hybrid_alt(alt) when is_map(alt), do: ManaCost.format(alt)
  defp format_hybrid_alt(other), do: inspect(other)

  defp describe_card_with_count(card, 1, proj), do: describe_card(card, proj)

  defp describe_card_with_count(card, count, proj),
    do: "#{describe_card(card, proj)} (#{count} identical copies)"

  defp describe_selection_card(%{kind: :mulligan_bottom}, card, count, remaining, proj, ctx) do
    base = describe_card_with_count(card, count, proj)

    if Map.get(ctx, :tactical_hints?, true) do
      base <> mulligan_bottom_hint(card, remaining, proj)
    else
      base
    end
  end

  defp describe_selection_card(%{kind: kind}, card, count, remaining, proj, ctx)
       when kind in [:discard, :cleanup_discard, :choose_discard] do
    base = describe_card_with_count(card, count, proj)

    if Map.get(ctx, :tactical_hints?, true) do
      base <> discard_selection_hint(card, remaining, proj, ctx)
    else
      base
    end
  end

  defp describe_selection_card(%{kind: kind} = spec, card, count, _remaining, proj, ctx)
       when kind in [:pay_cost_objects, :sacrifice_objects] do
    base = describe_card_with_count(card, count, proj)

    if Map.get(ctx, :tactical_hints?, true) do
      base <> sacrifice_selection_hint(card, spec, proj)
    else
      base
    end
  end

  defp describe_selection_card(_spec, card, count, _remaining, proj, _ctx),
    do: describe_card_with_count(card, count, proj)

  defp single_scry_hints(card, kind, proj, ctx) do
    by_id = StateFormatter.index_objects(proj)
    obj = resolve_selection_obj(card, by_id)
    me = proj.viewer_id
    types = List.wrap(Map.get(obj, :types, []))
    mv = object_mana_value(obj) || 0

    bf_lands =
      proj
      |> Map.get(:battlefield, [])
      |> Enum.count(&(&1.controller_id == me and :land in List.wrap(Map.get(&1, :types, []))))

    hand_lands =
      (get_in(proj, [:players, me, :hand]) || [])
      |> Enum.count(&(:land in List.wrap(Map.get(&1, :types, []))))

    reanim? = has_reanimation_synergy?(proj, ctx)

    cond do
      :land in types and bf_lands + hand_lands <= 3 ->
        {" [NEED LANDS (#{bf_lands} in play, #{hand_lands} in hand) — KEEP ON TOP!]", ""}

      :land in types and (bf_lands >= 6 or (bf_lands >= 4 and hand_lands >= 2)) ->
        {" [EXCESS LAND (#{bf_lands} in play, #{hand_lands} in hand)]",
         " [good skip — you already have plenty of lands]"}

      :creature in types and mv >= 6 and reanim? and kind == :surveil ->
        {" [uncastable MV #{mv}]", " [REANIMATION TARGET — PUT IN GRAVEYARD!]"}

      :creature in types and mv >= 6 and reanim? ->
        {" [uncastable MV #{mv} — consider BOTTOM]", ""}

      :land not in types and mv <= bf_lands + 2 ->
        {" [playable spell (MV #{mv}) — KEEP ON TOP if useful!]", ""}

      true ->
        {"", ""}
    end
  end

  defp discard_selection_hint(card, remaining, proj, ctx) do
    by_id = StateFormatter.index_objects(proj)
    obj = resolve_selection_obj(card, by_id)
    resolved_rem = Enum.map(remaining, &resolve_selection_obj(&1, by_id))
    me = proj.viewer_id
    types = List.wrap(Map.get(obj, :types, []))
    mv = object_mana_value(obj) || 0

    bf_lands =
      proj
      |> Map.get(:battlefield, [])
      |> Enum.count(&(&1.controller_id == me and :land in List.wrap(Map.get(&1, :types, []))))

    hand_lands = Enum.count(resolved_rem, &(:land in List.wrap(Map.get(&1, :types, []))))

    cond do
      :land in types and (bf_lands >= 6 or (bf_lands >= 4 and hand_lands >= 3)) ->
        " [EXCESS LAND (#{bf_lands} in play, #{hand_lands} in hand) — strong discard candidate]"

      :land in types and bf_lands <= 2 and hand_lands <= 1 ->
        " [CRITICAL LAND (only #{bf_lands} in play) — DO NOT discard!]"

      :creature in types and mv >= 6 and has_reanimation_synergy?(proj, ctx) ->
        " [REANIMATION TARGET (MV #{mv}) — great to discard to graveyard!]"

      true ->
        ""
    end
  end

  defp sacrifice_selection_hint(card, spec, proj) do
    by_id = StateFormatter.index_objects(proj)
    obj = resolve_selection_obj(card, by_id)
    me = proj.viewer_id
    types = List.wrap(Map.get(obj, :types, []))
    bf = Map.get(proj, :battlefield, [])

    my_lands =
      Enum.count(bf, &(&1.controller_id == me and :land in List.wrap(Map.get(&1, :types, []))))

    q_down = String.downcase(to_string(Map.get(spec, :question, "")))
    name_down = String.downcase(to_string(Map.get(obj, :name, "")))

    self_sac? =
      name_down != "" and String.contains?(q_down, name_down) and
        :creature in types and
        Enum.any?(Map.get(obj, :abilities, []), fn ab ->
          String.contains?(String.downcase(to_string(Map.get(ab, :text, ""))), "sacrifice")
        end)

    has_other_artifact_creature? =
      Enum.any?(bf, fn o ->
        o.controller_id == me and o.object_id != Map.get(obj, :object_id) and
          :artifact in List.wrap(Map.get(o, :types, [])) and
          :creature in List.wrap(Map.get(o, :types, []))
      end)

    has_equipment? = Enum.any?(bf, &(Map.get(&1, :attached_to) == Map.get(obj, :object_id)))

    cond do
      self_sac? and not has_other_artifact_creature? ->
        " [WARNING: SELF-SACRIFICE — destroys itself for nothing!]"

      :land in types and my_lands <= 4 ->
        " [CRITICAL: YOUR LAND (only #{my_lands} lands) — DO NOT sacrifice unless lethal!]"

      :land in types ->
        " [LAND — losing a mana source]"

      Map.get(obj, :token?, false) or
          (object_mana_value(obj) == 0 and :land not in types and not has_equipment?) ->
        " [expendable]"

      true ->
        ""
    end
  end

  defp mulligan_bottom_hint(card, remaining, proj) do
    by_id = StateFormatter.index_objects(proj)
    resolved_rem = Enum.map(remaining, &resolve_selection_obj(&1, by_id))
    obj = resolve_selection_obj(card, by_id)

    lands = Enum.filter(resolved_rem, &(:land in Map.get(&1, :types, [])))
    land_count = length(lands)
    land_colors = hand_land_colors(lands)
    types = Map.get(obj, :types, [])

    cond do
      :land in types and land_count <= 2 ->
        noun = if land_count == 1, do: "land", else: "lands"
        " [CRITICAL: only #{land_count} #{noun} in hand — DO NOT bottom!]"

      :land in types and land_count >= 5 ->
        " [EXCESS LAND (#{land_count} lands) — good bottom candidate]"

      :land not in types ->
        cost = Map.get(obj, :mana_cost) || %{}

        mv =
          Enum.reduce(cost, 0, fn
            {:X, _}, acc -> acc
            {_k, n}, acc when is_integer(n) -> acc + n
            _, acc -> acc
          end)

        needed =
          [:W, :U, :B, :R, :G]
          |> Enum.filter(&(Map.get(cost, &1, 0) > 0))
          |> Enum.map(&Atom.to_string/1)
          |> MapSet.new()

        cond do
          mv >= 5 ->
            " [high mana cost (MV #{mv}) — good bottom candidate]"

          land_count >= 1 and mv <= 4 and MapSet.size(needed) > 0 and
              not MapSet.subset?(needed, land_colors) ->
            " [off-color for current lands]"

          true ->
            ""
        end

      true ->
        ""
    end
  end

  defp resolve_selection_obj(card, by_id) when is_map(card) do
    case Map.get(card, :types) do
      list when is_list(list) and list != [] -> card
      _ -> Map.get(by_id, card_id(card), card)
    end
  end

  defp resolve_selection_obj(oid, by_id), do: Map.get(by_id, oid, %{object_id: oid})

  defp hand_land_colors(lands) do
    Enum.reduce(lands, MapSet.new(), fn land, acc ->
      subtypes = Map.get(land, :subtypes, [])

      basic =
        Enum.reduce(subtypes, MapSet.new(), fn sub, s ->
          case to_string(sub) do
            "Plains" -> MapSet.put(s, "W")
            "Island" -> MapSet.put(s, "U")
            "Swamp" -> MapSet.put(s, "B")
            "Mountain" -> MapSet.put(s, "R")
            "Forest" -> MapSet.put(s, "G")
            _ -> s
          end
        end)

      ab_text =
        land
        |> Map.get(:abilities, [])
        |> Enum.map_join(" ", &to_string(Map.get(&1, :text, "")))

      down = String.downcase(ab_text)

      from_abs =
        ~w(W U B R G)
        |> Enum.filter(&String.contains?(ab_text, "{#{&1}}"))
        |> MapSet.new()
        |> then(fn s ->
          if String.contains?(down, "any color"),
            do: MapSet.union(s, MapSet.new(~w(W U B R G))),
            else: s
        end)

      acc |> MapSet.union(basic) |> MapSet.union(from_abs)
    end)
  end

  defp unwrap_first_fallback(c, fallback, items) do
    case fallback.(c) do
      {[h | _], c2} -> {h, c2}
      {_, c2} -> {elem(hd(items), 0), c2}
    end
  end

  defp answer_choose_targets(proj, input, opts, ctx, fallback) do
    raw_legal = Map.get(opts, :legal_targets, [])
    min_t = Map.get(opts, :min_targets, 1)
    max_t = Map.get(opts, :max_targets, 1)
    desc = Map.get(opts, :description, "Choose target")
    legal = filter_noop_equip_target(raw_legal, proj)
    untap_ctx? = untap_target_context?(desc, proj)

    cond do
      legal == [] ->
        {[], nil, ctx}

      length(legal) == 1 and min_t == 1 ->
        {[hd(legal)], nil, ctx}

      min_t == 1 and max_t == 1 ->
        deduped = ActionDedup.dedup_targets(legal, proj)

        case deduped do
          [{only, _}] ->
            {[only], nil, ctx}

          many ->
            tactical? = Map.get(ctx, :tactical_hints?, true)
            reanimate_ctx? = graveyard_return_target_context?(legal, desc, proj)
            self_mill_ctx? = tactical? and self_mill_target_context?(proj, ctx)

            best_gy_tgt =
              if tactical? and reanimate_ctx?,
                do: best_graveyard_creature_target(many, proj),
                else: nil

            items =
              many
              |> Enum.take(@max_choice_options)
              |> Enum.map(fn {tgt, n} ->
                api_desc = describe_target_with_count(tgt, n, proj, untap_ctx?, tactical?, ctx)

                api_desc =
                  if best_gy_tgt != nil and tgt == best_gy_tgt,
                    do: api_desc <> " [STRONGEST REANIMATION TARGET]",
                    else: api_desc

                {tgt, api_desc, pretty_target(tgt, proj)}
              end)

            qspec = %{
              proj: proj,
              input: input,
              qkey: "target",
              kind: :targets,
              question: "Choose target",
              instructions:
                target_instructions(
                  desc,
                  untap_ctx?,
                  reanimate_ctx? and tactical?,
                  self_mill_ctx?
                )
            }

            {picked, trace, ctx} =
              ask_choice(qspec, items, ctx, fn c ->
                {[first | _], c2} = fallback.(c)
                {first, c2}
              end)

            {[picked], trace, ctx}
        end

      min_t == max_t and min_t in 2..3 ->
        answer_sequential_targets(proj, input, legal, min_t, desc, untap_ctx?, ctx, fallback)

      true ->
        items =
          legal
          |> Enum.take(40)
          |> Enum.map(
            &{&1, describe_target_with_count(&1, 1, proj, untap_ctx?), pretty_target(&1, proj)}
          )

        pick_targets_by_score(
          proj,
          input,
          items,
          {min_t, min(max_t, length(items))},
          desc,
          ctx,
          fallback
        )
    end
  end

  defp filter_noop_equip_target(legal, proj) when length(legal) > 1 do
    case Map.get(proj, :stack, []) do
      [%{stack_info: %{source: %{object_id: src_oid}} = info} | _] ->
        txt = String.downcase(to_string(Map.get(info, :rules_text) || Map.get(info, :text) || ""))

        if String.starts_with?(String.trim(txt), "equip") do
          case StateFormatter.find_object(proj, src_oid) do
            %{attached_to: host_id} when is_integer(host_id) ->
              filtered = Enum.reject(legal, &(&1 == {:object, host_id}))
              if filtered != [], do: filtered, else: legal

            _ ->
              legal
          end
        else
          legal
        end

      _ ->
        legal
    end
  end

  defp filter_noop_equip_target(legal, _proj), do: legal

  defp untap_target_context?(desc, proj) do
    down_desc = String.downcase(to_string(desc))

    String.contains?(down_desc, "untap") or
      case Map.get(proj, :stack, []) do
        [top | _] ->
          info = Map.get(top, :stack_info, %{})

          txt =
            String.downcase(to_string(Map.get(info, :rules_text) || Map.get(info, :text) || ""))

          String.contains?(txt, "untap")

        _ ->
          false
      end
  end

  defp graveyard_return_target_context?(legal, desc, proj) do
    down_desc = String.downcase(to_string(desc))

    not String.contains?(down_desc, "exile") and
      legal != [] and
      Enum.all?(legal, fn
        {:object, oid} ->
          case StateFormatter.find_object(proj, oid) do
            %{zone: :graveyard} = obj ->
              (Map.get(obj, :owner_id) || Map.get(obj, :controller_id)) == proj.viewer_id

            _ ->
              false
          end

        _ ->
          false
      end)
  end

  defp best_graveyard_creature_target(deduped, proj) do
    scored =
      deduped
      |> Enum.flat_map(fn {{:object, oid} = tgt, _n} ->
        case StateFormatter.find_object(proj, oid) do
          %{types: types} = obj ->
            if :creature in List.wrap(types),
              do: [{tgt, graveyard_creature_impact(obj)}],
              else: []

          _ ->
            []
        end
      end)

    case Enum.sort_by(scored, &elem(&1, 1), :desc) do
      [{top_tgt, top_score}, {_second_tgt, second_score} | _] when top_score > second_score + 2 ->
        top_tgt

      _ ->
        nil
    end
  end

  defp graveyard_creature_impact(obj) do
    p = if is_integer(obj.power), do: obj.power, else: 0
    t = if is_integer(obj.toughness), do: obj.toughness, else: 0
    mv = object_mana_value(obj) || 0

    kws = Map.get(obj, :keywords, [])

    kw_bonus =
      Enum.count(kws, fn k ->
        k in [
          :flying,
          :double_strike,
          :indestructible,
          :trample,
          :lifelink,
          :menace,
          :first_strike,
          :vigilance,
          :hexproof,
          :ward,
          :deathtouch,
          :haste
        ]
      end) * 2

    p + t + mv + kw_bonus
  end

  defp target_instructions(desc, true, _reanimate?, _self_mill?) do
    "Choose the best target (#{desc}). Prefer YOUR TAPPED lands or tapped creatures you want to untap (untapping an already-untapped permanent or opponent's land does nothing useful)."
  end

  defp target_instructions(desc, false, true, _self_mill?) do
    "GRAVEYARD RETURN / REANIMATION (#{desc}): Choose the BIGGEST, HIGHEST-VALUE threat or permanent in your graveyard to bring back (strongly prefer massive finishers with high power/toughness and strong keywords over small early creatures)."
  end

  defp target_instructions(desc, false, false, true) do
    "SELF-MILL GRAVEYARD SYNERGY (#{desc}): Your deck benefits from filling YOUR OWN graveyard (cost reduction, Delve, Flashback, Threshold, or Reanimation) — target YOURSELF (YOU) unless milling the opponent would win by decking them!"
  end

  defp target_instructions(desc, false, false, false) do
    "Choose the best target (#{desc}). Kill, bounce, counter, or burn OPPONENT threats or the OPPONENT; buff or protect YOUR own creatures. Never target YOURSELF (YOU) or YOUR own creatures with damage, removal, bounce, or counterspells unless there is a specific synergy."
  end

  defp target_instructions(desc, untap?), do: target_instructions(desc, untap?, false, false)

  defp describe_target_with_count(tgt, n, proj, untap_ctx?, tactical? \\ false, ctx \\ %{}) do
    base = describe_target(tgt, proj)

    base =
      cond do
        untap_ctx? ->
          case tgt do
            {:object, oid} ->
              case StateFormatter.find_object(proj, oid) do
                %{tapped?: false} -> base <> " [ALREADY UNTAPPED]"
                _ -> base
              end

            _ ->
              base
          end

        tactical? ->
          base <> target_effect_outcome_tag(tgt, proj, ctx)

        true ->
          base
      end

    if n > 1, do: "#{base} (#{n} identical copies)", else: base
  end

  defp self_mill_target_context?(proj, ctx) do
    case Map.get(proj, :stack, []) do
      [top | _] ->
        info = Map.get(top, :stack_info, %{})

        text =
          String.downcase(
            to_string(
              Map.get(info, :rules_text) || Map.get(info, :text) ||
                Enum.map_join(
                  Map.get(top, :abilities, []),
                  " ",
                  &to_string(Map.get(&1, :text, ""))
                )
            )
          )

        String.contains?(text, "mills") and has_self_mill_synergy?(proj, ctx)

      _ ->
        false
    end
  end

  defp has_self_mill_synergy?(proj, ctx) do
    gy_patterns = [
      "for each instant and sorcery card in your graveyard",
      "for each card in your graveyard",
      "delve",
      "flashback",
      "threshold",
      "seven or more cards in your graveyard"
    ]

    hand = get_in(proj, [:players, proj.viewer_id, :hand]) || []

    hand_has? =
      Enum.any?(hand, fn c ->
        Enum.any?(Map.get(c, :abilities, []), fn ab ->
          d = String.downcase(to_string(Map.get(ab, :text, "")))
          Enum.any?(gy_patterns, &String.contains?(d, &1))
        end)
      end)

    deck_has? =
      is_map(Map.get(ctx, :card_store)) and
        Enum.any?(Map.get(ctx, :deck_card_names, []), fn name ->
          case Preme.CardStore.fetch_by_name(ctx.card_store, name) do
            {:ok, %{oracle_text: txt}} when is_binary(txt) ->
              d = String.downcase(txt)
              Enum.any?(gy_patterns, &String.contains?(d, &1))

            _ ->
              false
          end
        end)

    hand_has? or deck_has? or has_reanimation_synergy?(proj, ctx)
  end

  defp target_effect_outcome_tag(tgt, proj, ctx) do
    case Map.get(proj, :stack, []) do
      [top | _] ->
        info = Map.get(top, :stack_info, %{})

        text =
          String.downcase(
            to_string(
              Map.get(info, :rules_text) || Map.get(info, :text) ||
                Enum.map_join(
                  Map.get(top, :abilities, []),
                  " ",
                  &to_string(Map.get(&1, :text, ""))
                )
            )
          )

        any_target? = String.contains?(text, "any target")
        hostile_spell? = hostile_target_text?(text)

        outcome =
          cond do
            String.contains?(text, "mills") and tgt == {:player, proj.viewer_id} and
                has_self_mill_synergy?(proj, ctx) ->
              " [TARGET YOURSELF — fuels your graveyard synergy!]"

            String.contains?(text, "return target") and
                String.contains?(text, "to its owner's hand") ->
              format_bounce_target_tag(tgt, proj)

            match = Regex.run(~r/gets -\d+\/-(\d+)/, text) ->
              [_, minus_t_str] = match
              {mt, _} = Integer.parse(minus_t_str)
              format_minus_toughness_target_tag(tgt, proj, mt)

            match = Regex.run(~r/deals (\d+) damage/, text) ->
              [_, dmg_str] = match
              {dmg, _} = Integer.parse(dmg_str)
              format_damage_target_tag(tgt, proj, dmg, any_target?)

            true ->
              ""
          end

        priority_tag =
          if hostile_spell?, do: opponent_threat_priority_tag(tgt, proj), else: ""

        outcome <> priority_tag

      _ ->
        ""
    end
  end

  defp hostile_target_text?(text) do
    Enum.any?(
      ["destroy ", "exile ", "deals ", "gets -", "return target", "sacrifice ", "can't attack"],
      &String.contains?(text, &1)
    )
  end

  defp opponent_threat_priority_tag({:object, oid}, proj) do
    case StateFormatter.find_object(proj, oid) do
      %{controller_id: ctrl, types: types} = obj when ctrl != proj.viewer_id ->
        cond do
          :planeswalker in List.wrap(types) ->
            " [HIGH-PRIORITY PLANESWALKER]"

          :creature in List.wrap(types) and engine_creature?(obj) ->
            " [HIGH-VALUE ENGINE]"

          true ->
            ""
        end

      _ ->
        ""
    end
  end

  defp opponent_threat_priority_tag(_, _proj), do: ""

  defp format_bounce_target_tag({:object, oid}, proj) do
    case StateFormatter.find_object(proj, oid) do
      %{controller_id: ctrl} = obj when ctrl != proj.viewer_id ->
        is_token? = Map.get(obj, :token?, false) == true or Map.get(obj, :kind) == :token

        has_value_etb? =
          Enum.any?(Map.get(obj, :abilities, []), fn ab ->
            d = ab |> Map.get(:text, "") |> to_string() |> String.trim() |> String.downcase()

            String.starts_with?(d, "when ") and String.contains?(d, "enters") and
              Enum.any?(
                ["create ", "draw ", "destroy ", "exile ", "each opponent loses", "return "],
                &String.contains?(d, &1)
              )
          end)

        cond do
          is_token? ->
            " [PERMANENTLY DESTROYS TOKEN!]"

          has_value_etb? ->
            " [CAUTION: bouncing lets opponent re-trigger ETB!]"

          true ->
            ""
        end

      _ ->
        ""
    end
  end

  defp format_bounce_target_tag(_, _proj), do: ""

  defp engine_creature?(obj) do
    obj
    |> Map.get(:abilities, [])
    |> Enum.any?(fn ab ->
      down = ab |> Map.get(:text, "") |> to_string() |> String.trim() |> String.downcase()

      # Skip one-shot ETB triggers (Wall of Omens, Elvish Visionary, Dwynen's Elite, Helpful Hunter)
      one_shot_etb? =
        String.starts_with?(down, "when ") and String.contains?(down, "enters") and
          not String.contains?(down, "whenever ")

      not one_shot_etb? and
        Enum.any?(
          [
            "add {",
            "create a ",
            "create x ",
            "draw a card",
            "deals 1 damage",
            "get +1/+1",
            "get +2/+2",
            "get +3/+3",
            "whenever you cast",
            "whenever another",
            "at the beginning of your upkeep"
          ],
          &String.contains?(down, &1)
        )
    end)
  end

  defp pending_stack_damage_to(oid, proj) do
    case Map.get(proj, :stack, []) do
      [_top | rest] when rest != [] ->
        Enum.reduce(rest, 0, fn item, acc ->
          info = Map.get(item, :stack_info, %{})
          tgts = List.wrap(Map.get(info, :targets, []))

          if {:object, oid} in tgts do
            txt =
              String.downcase(
                to_string(
                  Map.get(info, :rules_text) || Map.get(info, :text) ||
                    Enum.map_join(
                      Map.get(item, :abilities, []),
                      " ",
                      &to_string(Map.get(&1, :text, ""))
                    )
                )
              )

            case Regex.run(~r/deals (\d+) damage/, txt) do
              [_, d_str] ->
                case Integer.parse(d_str) do
                  {d, _} -> acc + d
                  _ -> acc
                end

              _ ->
                acc
            end
          else
            acc
          end
        end)

      _ ->
        0
    end
  end

  defp format_minus_toughness_target_tag({:object, oid}, proj, mt) when mt > 0 do
    case StateFormatter.find_object(proj, oid) do
      %{toughness: t} = obj when is_integer(t) ->
        pending = pending_stack_damage_to(oid, proj)
        rem_t = max(t - Map.get(obj, :damage_marked, 0) - pending, 0)

        cond do
          rem_t <= mt and pending > 0 ->
            " [KILLS IT (combined with pending stack damage)!]"

          rem_t <= mt ->
            " [KILLS IT!]"

          true ->
            " [does NOT kill — survives at #{rem_t - mt} toughness]"
        end

      _ ->
        ""
    end
  end

  defp format_minus_toughness_target_tag(_, _, _), do: ""

  defp format_damage_target_tag({:player, pid}, proj, dmg, _any_target?) when dmg > 0 do
    if pid != proj.viewer_id do
      life = get_in(proj, [:players, pid, :life])

      if is_integer(life) and life > 0 and dmg >= life,
        do: " [LETHAL — WINS THE GAME!]",
        else: ""
    else
      ""
    end
  end

  defp format_damage_target_tag({:object, oid}, proj, dmg, any_target?) when dmg > 0 do
    case StateFormatter.find_object(proj, oid) do
      %{toughness: t} = obj when is_integer(t) ->
        pending = pending_stack_damage_to(oid, proj)
        rem_t = max(t - Map.get(obj, :damage_marked, 0) - pending, 0)
        pwr = Map.get(obj, :power) || 0
        opp_ctrl? = Map.get(obj, :controller_id) != proj.viewer_id

        cond do
          :indestructible in Map.get(obj, :keywords, []) ->
            " [indestructible — survives damage]"

          rem_t <= dmg and pending > 0 ->
            " [KILLS IT (combined with pending stack damage)!]"

          rem_t <= dmg and any_target? and opp_ctrl? and pwr <= 1 and not engine_creature?(obj) ->
            " [low-power blocker — consider burning opponent or bigger threat]"

          rem_t <= dmg ->
            " [KILLS IT!]"

          true ->
            " [does NOT kill — survives with #{dmg + pending} dmg]"
        end

      _ ->
        ""
    end
  end

  defp format_damage_target_tag(_, _, _, _), do: ""

  defp answer_sequential_targets(proj, input, legal, count, desc, untap_ctx?, ctx, fallback) do
    init = {:ok, [], [], legal, [], %{latency_ms: 0, input_tokens: 0, prompt_requests: []}, ctx}

    result =
      Enum.reduce_while(1..count, init, fn step_idx,
                                           {:ok, chosen_tgts, chosen_names, remaining, subs_rev,
                                            meta_acc, c} ->
        deduped = ActionDedup.dedup_targets(remaining, proj)

        case deduped do
          [{only, _}] ->
            name = pretty_target(only, proj)
            next_rem = List.delete(remaining, only)

            {:cont,
             {:ok, chosen_tgts ++ [only], chosen_names ++ [name], next_rem, subs_rev, meta_acc, c}}

          many ->
            step_input = append_committed(input, "TARGETS", chosen_names)

            step_inst =
              "#{target_instructions(desc, untap_ctx?)} (Target ##{step_idx} of #{count}.)"

            raw_opts =
              many
              |> Enum.take(@max_choice_options)
              |> Enum.map(fn {tgt, n} ->
                {tgt, describe_target_with_count(tgt, n, proj, untap_ctx?),
                 pretty_target(tgt, proj)}
              end)

            case run_single_combat_step(
                   proj,
                   :targets,
                   step_input,
                   "tgt_#{step_idx}",
                   step_inst,
                   "Target ##{step_idx} of #{count}",
                   "Target",
                   raw_opts,
                   c
                 ) do
              {:ok, picked_tgt, sub, call_meta, c2} ->
                picked_name = pretty_target(picked_tgt, proj)
                next_rem = List.delete(remaining, picked_tgt)

                {:cont,
                 {:ok, chosen_tgts ++ [picked_tgt], chosen_names ++ [picked_name], next_rem,
                  [sub | subs_rev], merge_call_meta(meta_acc, call_meta), c2}}

              {:error, reason, err_meta, c2} ->
                {:halt,
                 {:error, reason, "Target ##{step_idx} of #{count}", "tgt_#{step_idx}", subs_rev,
                  merge_call_meta(meta_acc, err_meta), c2}}
            end
        end
      end)

    case result do
      {:ok, chosen_tgts, chosen_names, _rem, subs_rev, call_meta, c2} ->
        headline = "Target " <> Enum.join(chosen_names, ", ")

        trace =
          base_trace(
            proj,
            c2,
            :targets,
            headline,
            "Choose targets (#{desc})",
            :probability,
            call_meta
          )
          |> Map.put(:sub_decisions, Enum.reverse(subs_rev))

        {chosen_tgts, trace, c2}

      {:error, reason, failed_subject, failed_qkey, subs_rev, call_meta, c2} ->
        {ans, c3} = fallback.(c2)

        trace =
          build_sequential_fallback_trace(
            proj,
            c3,
            :targets,
            "Choose targets",
            failed_subject,
            failed_qkey,
            subs_rev,
            call_meta,
            reason
          )

        {ans, trace, c3}
    end
  end

  # --- Coordinated Combat Decisions ---

  defp answer_declare_attackers(proj, input, opts, ctx, fallback) do
    candidates = Map.get(opts, :candidates, [])
    valid_targets = Map.get(opts, :valid_targets, [])

    if candidates == [] or valid_targets == [] do
      {%{}, nil, ctx}
    else
      case CoordinatedDecision.plan_attackers(
             proj,
             candidates,
             valid_targets,
             &describe_target/2,
             tactical_hints?: Map.get(ctx, :tactical_hints?, true),
             crackback_hint?: Map.get(ctx, :crackback_hint?, false)
           ) do
        {:joint, items} ->
          qspec = %{
            proj: proj,
            input: input,
            qkey: "attackers",
            kind: :attackers,
            question: "Declare attackers",
            instructions:
              "Choose your complete attack squad for this combat. Attack when profitable, racing, or pushing lethal; hold back creatures that get eaten for free or are needed to survive the crackback."
          }

          ask_choice(qspec, items, ctx, fallback)

        {:sequential, ordered_ids} ->
          run_sequential_attackers(proj, input, ordered_ids, valid_targets, ctx, fallback)
      end
    end
  end

  defp run_sequential_attackers(proj, base_input, ordered_ids, valid_targets, ctx, fallback) do
    by_id = StateFormatter.index_objects(proj)

    result =
      Enum.reduce_while(
        ordered_ids,
        {:ok, %{}, [], [], %{latency_ms: 0, input_tokens: 0, prompt_requests: []}, ctx},
        &step_sequential_attacker(&1, &2, proj, base_input, valid_targets, by_id)
      )

    case result do
      {:ok, assignments, _committed, subs_rev, call_meta, c2} ->
        headline = combat_headline(:attackers, map_size(assignments))

        trace =
          base_trace(proj, c2, :attackers, headline, "Declare attackers", :probability, call_meta)
          |> Map.put(:sub_decisions, Enum.reverse(subs_rev))

        {assignments, trace, c2}

      {:error, reason, failed_subject, failed_qkey, subs_rev, call_meta, c2} ->
        {ans, c3} = fallback.(c2)

        trace =
          build_sequential_fallback_trace(
            proj,
            c3,
            :attackers,
            "Declare attackers",
            failed_subject,
            failed_qkey,
            subs_rev,
            call_meta,
            reason
          )

        {ans, trace, c3}
    end
  end

  defp step_sequential_attacker(
         aid,
         {:ok, acc_map, committed_labels, subs_rev, meta_acc, c},
         proj,
         base_input,
         valid_targets,
         by_id
       ) do
    step_input = append_committed(base_input, "ATTACKERS", committed_labels)

    case ask_single_attacker(proj, step_input, aid, valid_targets, by_id, c) do
      {:ok, chosen_tgt, sub, call_meta, c2} ->
        {next_map, next_committed} =
          record_attacker_choice(acc_map, committed_labels, aid, chosen_tgt, sub.subject, proj)

        {:cont,
         {:ok, next_map, next_committed, [sub | subs_rev], merge_call_meta(meta_acc, call_meta),
          c2}}

      {:error, reason, err_meta, c2} ->
        subject = pretty_obj_name(Map.get(by_id, aid), aid)

        {:halt,
         {:error, reason, subject, "atk_#{aid}", subs_rev, merge_call_meta(meta_acc, err_meta),
          c2}}
    end
  end

  defp record_attacker_choice(acc_map, committed, _aid, nil, _subject, _proj),
    do: {acc_map, committed}

  defp record_attacker_choice(acc_map, committed, aid, chosen_tgt, subject, proj) do
    lbl = "#{subject} -> #{pretty_target(chosen_tgt, proj)}"
    {Map.put(acc_map, aid, chosen_tgt), committed ++ [lbl]}
  end

  defp ask_single_attacker(proj, step_input, aid, valid_targets, by_id, ctx) do
    obj = Map.get(by_id, aid)
    api_label = StateFormatter.short_obj_label(obj, aid)
    pretty_name = pretty_obj_name(obj, aid)

    raw_opts =
      [{nil, "Do not attack (keep #{api_label} back to block)", "Hold back"}] ++
        Enum.map(valid_targets, fn tgt ->
          {tgt, "Attack #{describe_target(tgt, proj)} with #{api_label}",
           "Attack #{pretty_target(tgt, proj)}"}
        end)

    run_single_combat_step(
      proj,
      :attackers,
      step_input,
      "atk_#{aid}",
      "Should #{api_label} join the attack given the attackers already committed? Attack when profitable or pushing lethal; hold back if opponent can profitably block.",
      pretty_name,
      "Hold back",
      raw_opts,
      ctx
    )
  end

  defp answer_declare_blockers(proj, input, opts, ctx, fallback) do
    candidates = Map.get(opts, :candidates, [])
    attackers = Map.get(opts, :attackers, [])

    if candidates == [] or attackers == [] do
      {%{}, nil, ctx}
    else
      case CoordinatedDecision.plan_blockers(
             proj,
             candidates,
             attackers,
             offer: opts,
             combat_math?: Map.get(ctx, :combat_math?, true)
           ) do
        {:auto, empty} ->
          {empty, nil, ctx}

        {:joint, items} ->
          qspec = %{
            proj: proj,
            input: input,
            qkey: "blockers",
            kind: :blockers,
            question: "Declare blockers",
            instructions:
              "Choose your complete coordinated blocking plan for this combat. Prefer FREE KILL blocks, clean trades against bigger threats, double-blocks that kill an attacker, or chump-blocking only to prevent lethal damage."
          }

          ask_choice(qspec, items, ctx, fallback)

        {:sequential, offer} ->
          run_sequential_blockers(proj, input, offer, ctx, fallback)
      end
    end
  end

  defp run_sequential_blockers(proj, base_input, offer, ctx, fallback) do
    by_id = StateFormatter.index_objects(proj)

    result =
      Enum.reduce_while(
        offer.candidates,
        {:ok, %{}, [], [], %{latency_ms: 0, input_tokens: 0, prompt_requests: []}, ctx},
        &step_sequential_blocker(&1, &2, proj, base_input, by_id, offer)
      )

    case result do
      {:ok, raw_assignments, _committed, subs_rev, call_meta, c2} ->
        assignments = Map.reject(raw_assignments, fn {_, v} -> v == :skip end)
        headline = combat_headline(:blockers, map_size(assignments))

        trace =
          base_trace(proj, c2, :blockers, headline, "Declare blockers", :probability, call_meta)
          |> Map.put(:sub_decisions, Enum.reverse(subs_rev))

        {assignments, trace, c2}

      {:error, reason, failed_subject, failed_qkey, subs_rev, call_meta, c2} ->
        {ans, c3} = fallback.(c2)

        trace =
          build_sequential_fallback_trace(
            proj,
            c3,
            :blockers,
            "Declare blockers",
            failed_subject,
            failed_qkey,
            subs_rev,
            call_meta,
            reason
          )

        {ans, trace, c3}
    end
  end

  defp step_sequential_blocker(
         bid,
         {:ok, acc_map, committed_labels, subs_rev, meta_acc, c},
         proj,
         base_input,
         by_id,
         offer
       ) do
    legal_atks = Preme.Combat.legal_next_assignments(offer, acc_map, bid)
    step_input = append_committed(base_input, "BLOCKS", committed_labels)

    case ask_single_blocker(proj, step_input, bid, legal_atks, by_id, c) do
      {:ok, chosen_atks, sub, call_meta, c2} ->
        {next_map, next_committed} =
          record_blocker_choice(acc_map, committed_labels, bid, chosen_atks, sub.subject, by_id)

        {:cont,
         {:ok, next_map, next_committed, [sub | subs_rev], merge_call_meta(meta_acc, call_meta),
          c2}}

      {:error, reason, err_meta, c2} ->
        subject = pretty_obj_name(Map.get(by_id, bid), bid)

        {:halt,
         {:error, reason, subject, "blk_#{bid}", subs_rev, merge_call_meta(meta_acc, err_meta),
          c2}}
    end
  end

  defp record_blocker_choice(acc, labels, bid, :skip, subject, _by_id),
    do: {Map.put(acc, bid, :skip), labels ++ ["#{subject} skips"]}

  defp record_blocker_choice(acc, labels, bid, aids, subject, by_id) do
    targets = Enum.map_join(aids, " + ", &pretty_obj_name(by_id[&1], &1))
    {Map.put(acc, bid, aids), labels ++ ["#{subject} blocks #{targets}"]}
  end

  defp ask_single_blocker(proj, step_input, bid, legal_atks, by_id, ctx) do
    b_obj = Map.get(by_id, bid)
    b_api = StateFormatter.short_obj_label(b_obj, bid)
    b_pretty = pretty_obj_name(b_obj, bid)

    raw_opts =
      Enum.map(legal_atks, fn
        :skip ->
          {:skip, "Do not block with #{b_api}", "No block"}

        aids ->
          api = Enum.map_join(aids, " + ", &StateFormatter.short_obj_label(by_id[&1], &1))
          pretty = Enum.map_join(aids, " + ", &pretty_obj_name(by_id[&1], &1))
          {aids, "Block #{api} with #{b_api}", "Block #{pretty}"}
      end)

    run_single_combat_step(
      proj,
      :blockers,
      step_input,
      "blk_#{bid}",
      "Should #{b_api} block one of these legal attackers, taking already-committed blocks into account? Prefer profitable blocks, clean trades, coordinated double-blocks, or preventing lethal.",
      b_pretty,
      "No block",
      raw_opts,
      ctx
    )
  end

  defp run_single_combat_step(
         proj,
         kind,
         step_input,
         qkey,
         instructions,
         subject,
         default_label,
         raw_opts,
         ctx
       ) do
    {indexed, rng} = PremeAgents.Decision.index(raw_opts, ctx.rng)
    ctx = %{ctx | rng: rng}

    criteria = Map.new(indexed, fn {k, _v, api_desc, _p} -> {k, api_desc} end)

    questions = %{
      qkey => %{"type" => "choice", "instructions" => instructions, "criteria" => criteria}
    }

    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: indexed})

    case call_api(step_input, questions, ctx) do
      {:ok, answers, call_meta, c2} ->
        ans = Map.get(answers, qkey, %{})
        {chosen_key, _non_top?, c3} = sample_choice_answer(ans, c2)
        probs = Map.get(ans, "probabilities", %{})

        opt_entries =
          build_choice_options(indexed, probs, chosen_key)

        chosen_entry = Enum.find(opt_entries, & &1.chosen?)
        chosen_val = lookup_option_value(indexed, chosen_key)

        sub = %{
          subject: subject,
          question_key: qkey,
          kind: kind,
          metric: :probability,
          chosen_label: (chosen_entry && chosen_entry.label) || default_label,
          top_prob: chosen_entry && chosen_entry.prob,
          choice_probabilities: Map.take(probs, Map.keys(criteria)),
          chosen_key: chosen_key,
          options: opt_entries,
          fallback?: false,
          fallback_reason: nil
        }

        tagged_meta =
          Map.update(call_meta, :prompt_requests, [], fn reqs ->
            Enum.map(reqs, &Map.put(&1, :label, subject))
          end)

        {:ok, chosen_val, sub, tagged_meta, c3}

      {:error, reason, err_meta, c2} ->
        tagged_err =
          Map.update(err_meta, :prompt_requests, [], fn reqs ->
            Enum.map(reqs, &Map.put(&1, :label, subject))
          end)

        {:error, reason, tagged_err, c2}
    end
  end

  defp append_committed(input, _kind_label, []), do: input

  defp append_committed(input, kind_label, labels) do
    scope = if kind_label in ["ATTACKERS", "BLOCKERS"], do: " THIS COMBAT", else: ""
    input <> "\nALREADY COMMITTED #{kind_label}#{scope}: " <> Enum.join(labels, "; ")
  end

  defp merge_call_meta(a, b) do
    %{
      latency_ms: Map.get(a, :latency_ms, 0) + Map.get(b, :latency_ms, 0),
      input_tokens: Map.get(a, :input_tokens, 0) + Map.get(b, :input_tokens, 0),
      prompt_requests: Map.get(a, :prompt_requests, []) ++ Map.get(b, :prompt_requests, [])
    }
  end

  defp lookup_option_value(opts_list, key) do
    Enum.find_value(opts_list, fn {k, val, _api, _pretty} -> if k == key, do: val end)
  end

  defp combat_headline(:attackers, 0), do: "No attackers declared"
  defp combat_headline(:attackers, n), do: "Attack with #{n} creature#{plural(n)}"
  defp combat_headline(:blockers, 0), do: "No blocks declared"
  defp combat_headline(:blockers, n), do: "Block with #{n} creature#{plural(n)}"

  # --- Core API Question Primitives ---

  defp ask_noul(
         %{
           proj: proj,
           input: input,
           qkey: qkey,
           kind: kind,
           question: question,
           labels: {yes_l, no_l}
         } = qspec,
         ctx,
         fallback
       ) do
    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: nil})
    questions = %{qkey => %{"type" => "noul", "instructions" => qspec.instructions}}

    case call_api(input, questions, ctx) do
      {:ok, answers, call_meta, ctx} ->
        p_yes = clamp_prob(get_in(answers, [qkey, "noul"]))
        p_no = Float.round(1.0 - p_yes, 4)
        yes? = p_yes >= 0.5

        options =
          [
            %{label: yes_l, prob: p_yes, score: nil, chosen?: yes?},
            %{label: no_l, prob: p_no, score: nil, chosen?: not yes?}
          ]
          |> Enum.sort_by(&(-(&1.prob || 0.0)))

        headline = if yes?, do: yes_l, else: no_l

        trace =
          base_trace(proj, ctx, kind, headline, question, :yes_no, call_meta)
          |> Map.put(:question_key, qkey)
          |> Map.put(:yes_answer, yes?)
          |> Map.put(:yes_prob, p_yes)
          |> Map.put(:options, options)

        {yes?, trace, ctx}

      {:error, reason, err_meta, ctx} ->
        {ans, ctx2} = fallback.(ctx)

        {ans,
         build_fallback_trace(proj, ctx2, kind, question, inspect(reason), err_meta)
         |> Map.put(:question_key, qkey), ctx2}
    end
  end

  defp ask_choice(_qspec, [{only, _, _}], ctx, _fallback), do: {only, nil, ctx}

  defp ask_choice(%{proj: proj, kind: kind, question: question} = qspec, [], ctx, fallback) do
    {ans, trace, ctx2} = fallback_with_trace(proj, kind, question, ctx, fallback)
    {ans, Map.put(trace, :question_key, qspec.qkey), ctx2}
  end

  defp ask_choice(
         %{proj: proj, input: input, kind: kind, question: question} = qspec,
         items,
         ctx,
         fallback
       ) do
    {indexed, rng} = PremeAgents.Decision.index(items, ctx.rng)
    ctx = %{ctx | rng: rng}

    criteria = Map.new(indexed, fn {k, _v, api_desc, _pretty} -> {k, api_desc} end)
    by_key = Map.new(indexed, fn {k, v, _api, pretty} -> {k, {v, pretty}} end)
    shared_mode = effective_shared_choice_mode(ctx, indexed)

    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: indexed})

    {questions, shared_meta} =
      build_shared_choice_questions(shared_mode, qspec, indexed, criteria)

    case call_api(input, questions, ctx) do
      {:ok, answers, call_meta, ctx} ->
        ans = merge_shared_choice_answers(shared_mode, qspec, indexed, answers, shared_meta)

        result =
          if shared_mode == :single do
            maybe_debias_choice_answer(qspec, indexed, ans, call_meta, ctx)
          else
            {ans, call_meta, ctx}
          end

        case result do
          {:error, reason, err_meta, failed_ctx} ->
            {val, ctx2} = fallback.(failed_ctx)

            {val,
             build_fallback_trace(proj, ctx2, kind, question, inspect(reason), err_meta)
             |> put_choice_question_key(shared_mode, qspec.qkey, indexed), ctx2}

          {final_ans, final_meta, ctx} ->
            effective_ctx =
              if shared_mode == :score_only, do: Map.put(ctx, :anti_vote_split?, false), else: ctx

            decode_choice_response(
              qspec,
              shared_mode,
              indexed,
              by_key,
              final_ans,
              final_meta,
              effective_ctx,
              fallback
            )
        end

      {:error, reason, err_meta, ctx} ->
        {val, ctx2} = fallback.(ctx)

        {val,
         build_fallback_trace(proj, ctx2, kind, question, inspect(reason), err_meta)
         |> put_choice_question_key(shared_mode, qspec.qkey, indexed), ctx2}
    end
  end

  defp score_choice_qkey(qkey, opt_key), do: "#{qkey}_s_#{opt_key}"

  defp put_choice_question_key(trace, :score_only, qkey, indexed) do
    qkeys = Enum.map(indexed, fn {k, _v, _api, _p} -> score_choice_qkey(qkey, k) end)
    put_batch_question_keys(trace, qkeys)
  end

  defp put_choice_question_key(trace, _shared_mode, qkey, _indexed) do
    Map.put(trace, :question_key, qkey)
  end

  defp put_batch_question_keys(trace, [single]) do
    trace
    |> Map.put(:question_key, single)
    |> Map.put(:question_keys, [single])
  end

  defp put_batch_question_keys(trace, [_ | _] = qkeys) do
    Map.put(trace, :question_keys, qkeys)
  end

  defp put_batch_question_keys(trace, _), do: trace

  defp effective_shared_choice_mode(ctx, indexed) do
    mode = Map.get(ctx, :shared_choice_mode, :single)

    cond do
      mode == :single or length(indexed) < 2 or (ctx.temperature || 0.0) > 0.0 ->
        :single

      mode in [:score_only, :score_ensemble] and length(indexed) > 8 ->
        :debias

      mode in [:debias, :factored, :score_only, :score_ensemble] ->
        mode

      true ->
        :single
    end
  end

  defp build_shared_choice_questions(:single, qspec, _indexed, criteria) do
    {%{
       qspec.qkey => %{
         "type" => "choice",
         "instructions" => qspec.instructions,
         "criteria" => criteria
       }
     }, %{}}
  end

  defp build_shared_choice_questions(:debias, qspec, indexed, criteria) do
    {rev_criteria, rev_to_orig} = build_reversed_criteria(indexed)

    {%{
       qspec.qkey => %{
         "type" => "choice",
         "instructions" => qspec.instructions,
         "criteria" => criteria
       },
       "#{qspec.qkey}_rev" => %{
         "type" => "choice",
         "instructions" => qspec.instructions,
         "criteria" => rev_criteria
       }
     }, %{rev_to_orig: rev_to_orig}}
  end

  defp build_shared_choice_questions(:factored, qspec, indexed, criteria) do
    {rev_criteria, rev_to_orig} = build_reversed_criteria(indexed)

    base_qs = %{
      qspec.qkey => %{
        "type" => "choice",
        "instructions" => qspec.instructions,
        "criteria" => criteria
      },
      "#{qspec.qkey}_rev" => %{
        "type" => "choice",
        "instructions" => qspec.instructions,
        "criteria" => rev_criteria
      }
    }

    passive = find_passive_option(qspec.kind, indexed)

    if passive != nil and length(indexed) >= 3 do
      {pass_k, _pv, pass_api, _pp} = passive
      active = Enum.reject(indexed, fn {k, _, _, _} -> k == pass_k end)

      act_indexed =
        active
        |> Enum.with_index()
        |> Enum.map(fn {{orig_k, _v, api_desc, _p}, i} ->
          {"a" <> String.pad_leading(Integer.to_string(i), 3, "0"), orig_k, api_desc}
        end)

      act_criteria = Map.new(act_indexed, fn {ak, _ok, api} -> {ak, api} end)
      act_to_orig = Map.new(act_indexed, fn {ak, ok, _api} -> {ak, ok} end)

      extra_qs = %{
        "#{qspec.qkey}_act" => %{
          "type" => "noul",
          "instructions" =>
            "#{qspec.instructions} Should you take an active play right now rather than '#{pass_api}'?"
        },
        "#{qspec.qkey}_active" => %{
          "type" => "choice",
          "instructions" => "#{qspec.instructions} Assuming you act, which active play is best?",
          "criteria" => act_criteria
        }
      }

      {Map.merge(base_qs, extra_qs),
       %{rev_to_orig: rev_to_orig, pass_k: pass_k, act_to_orig: act_to_orig}}
    else
      {base_qs, %{rev_to_orig: rev_to_orig}}
    end
  end

  defp build_shared_choice_questions(:score_only, qspec, indexed, _criteria) do
    qs =
      Map.new(indexed, fn {k, _v, api_desc, _p} ->
        {score_choice_qkey(qspec.qkey, k),
         %{
           "type" => "score",
           "instructions" => "#{qspec.instructions}\nRate this option right now: #{api_desc}",
           "criteria" => ["Terrible", "Weak", "Okay", "Strong", "Best"]
         }}
      end)

    {qs, %{}}
  end

  defp build_shared_choice_questions(:score_ensemble, qspec, indexed, criteria) do
    {rev_criteria, rev_to_orig} = build_reversed_criteria(indexed)

    choice_qs = %{
      qspec.qkey => %{
        "type" => "choice",
        "instructions" => qspec.instructions,
        "criteria" => criteria
      },
      "#{qspec.qkey}_rev" => %{
        "type" => "choice",
        "instructions" => qspec.instructions,
        "criteria" => rev_criteria
      }
    }

    score_qs =
      Map.new(indexed, fn {k, _v, api_desc, _p} ->
        {score_choice_qkey(qspec.qkey, k),
         %{
           "type" => "score",
           "instructions" => "#{qspec.instructions}\nRate this option right now: #{api_desc}",
           "criteria" => ["Terrible", "Weak", "Okay", "Strong", "Best"]
         }}
      end)

    {Map.merge(choice_qs, score_qs), %{rev_to_orig: rev_to_orig}}
  end

  defp build_reversed_criteria(indexed) do
    rev_indexed =
      indexed
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.map(fn {{orig_k, _val, api_desc, _pretty}, rev_idx} ->
        rev_k = "o" <> String.pad_leading(Integer.to_string(rev_idx), 3, "0")
        {rev_k, orig_k, api_desc}
      end)

    {Map.new(rev_indexed, fn {rk, _ok, api} -> {rk, api} end),
     Map.new(rev_indexed, fn {rk, ok, _api} -> {rk, ok} end)}
  end

  defp find_passive_option(:priority, indexed),
    do: Enum.find(indexed, fn {_k, v, _a, _p} -> v == :pass_priority end)

  defp find_passive_option(kind, indexed) when kind in [:attackers, :blockers],
    do: Enum.find(indexed, fn {_k, v, _a, _p} -> is_map(v) and map_size(v) == 0 end)

  defp find_passive_option(_kind, _indexed), do: nil

  defp merge_shared_choice_answers(:single, qspec, _indexed, answers, _meta) do
    Map.get(answers, qspec.qkey, %{})
  end

  defp merge_shared_choice_answers(:debias, qspec, indexed, answers, %{rev_to_orig: rev_to_orig}) do
    avg = average_fwd_rev_probs(qspec.qkey, indexed, answers, rev_to_orig)
    {best_k, _} = Enum.max_by(avg, &elem(&1, 1))
    %{"choice" => best_k, "probabilities" => avg}
  end

  defp merge_shared_choice_answers(:factored, qspec, indexed, answers, meta) do
    avg = average_fwd_rev_probs(qspec.qkey, indexed, answers, meta.rev_to_orig)

    case Map.get(meta, :pass_k) do
      nil ->
        {best_k, _} = Enum.max_by(avg, &elem(&1, 1))
        %{"choice" => best_k, "probabilities" => avg}

      pass_k ->
        p_pass_debias = Map.get(avg, pass_k) || 0.0

        p_act_noul =
          clamp_prob(get_in(answers, ["#{qspec.qkey}_act", "noul"]))

        p_act_joint = 0.5 * (1.0 - p_pass_debias) + 0.5 * p_act_noul
        p_pass_joint = 1.0 - p_act_joint

        active_ks = indexed |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == pass_k))
        debias_act_sum = Enum.reduce(active_ks, 0.0, &(Map.get(avg, &1, 0.0) + &2))

        raw_act_probs = get_in(answers, ["#{qspec.qkey}_active", "probabilities"]) || %{}

        act_probs_by_orig =
          Enum.reduce(raw_act_probs, %{}, fn {ak, p}, acc ->
            case Map.fetch(meta.act_to_orig, ak) do
              {:ok, ok} -> Map.put(acc, ok, p)
              :error -> acc
            end
          end)

        act_q_sum = Enum.reduce(active_ks, 0.0, &(Map.get(act_probs_by_orig, &1, 0.0) + &2))

        final_probs =
          Enum.reduce(active_ks, %{pass_k => Float.round(p_pass_joint, 4)}, fn k, acc ->
            p_d =
              if debias_act_sum > 0.0,
                do: Map.get(avg, k, 0.0) / debias_act_sum,
                else: 1.0 / length(active_ks)

            p_a =
              if act_q_sum > 0.0,
                do: Map.get(act_probs_by_orig, k, 0.0) / act_q_sum,
                else: p_d

            Map.put(acc, k, Float.round(p_act_joint * (0.5 * p_d + 0.5 * p_a), 4))
          end)

        {best_k, _} = Enum.max_by(final_probs, &elem(&1, 1))
        %{"choice" => best_k, "probabilities" => final_probs}
    end
  end

  defp merge_shared_choice_answers(:score_only, qspec, indexed, answers, _meta) do
    probs = score_answers_to_probs(qspec.qkey, indexed, answers, 1.8)
    {best_k, _} = Enum.max_by(probs, &elem(&1, 1))
    %{"choice" => best_k, "probabilities" => probs}
  end

  defp merge_shared_choice_answers(
         :score_ensemble,
         qspec,
         indexed,
         answers,
         %{rev_to_orig: rev_to_orig}
       ) do
    p_debias = average_fwd_rev_probs(qspec.qkey, indexed, answers, rev_to_orig)
    p_score = score_answers_to_probs(qspec.qkey, indexed, answers, 1.8)

    blended =
      Map.new(indexed, fn {k, _v, _a, _p} ->
        {k, Float.round(0.5 * Map.get(p_debias, k, 0.0) + 0.5 * Map.get(p_score, k, 0.0), 4)}
      end)

    {best_k, _} = Enum.max_by(blended, &elem(&1, 1))
    %{"choice" => best_k, "probabilities" => blended}
  end

  defp average_fwd_rev_probs(qkey, indexed, answers, rev_to_orig) do
    fwd = get_in(answers, [qkey, "probabilities"]) || %{}
    rev_raw = get_in(answers, ["#{qkey}_rev", "probabilities"]) || %{}

    rev =
      Enum.reduce(rev_raw, %{}, fn {rk, p}, acc ->
        case Map.fetch(rev_to_orig, rk) do
          {:ok, ok} -> Map.put(acc, ok, p)
          :error -> acc
        end
      end)

    Map.new(indexed, fn {ok, _v, _a, _p} ->
      pf = Map.get(fwd, ok) || 0.0
      pr = Map.get(rev, ok) || 0.0
      {ok, Float.round((pf + pr) / 2.0, 4)}
    end)
  end

  defp score_answers_to_probs(qkey, indexed, answers, beta) do
    scores =
      Enum.map(indexed, fn {k, _v, _a, _p} ->
        sc =
          get_in(answers, [score_choice_qkey(qkey, k), "score"]) * 1.0

        {k, sc}
      end)

    max_sc = scores |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 2.0 end)
    exps = Enum.map(scores, fn {k, sc} -> {k, :math.exp(beta * (sc - max_sc))} end)
    z = Enum.reduce(exps, 0.0, fn {_k, e}, acc -> acc + e end)

    Map.new(exps, fn {k, e} ->
      {k, Float.round(if(z > 0.0, do: e / z, else: 1.0 / length(indexed)), 4)}
    end)
  end

  # Adaptive order-reversal debiasing: when a choice is genuinely close
  # (top1 - top2 < debias_margin), re-query with reversed option order and
  # average calibrated probabilities to cancel both primacy and recency bias.
  defp maybe_debias_choice_answer(
         %{input: input, qkey: qkey, instructions: instructions},
         indexed,
         ans,
         call_meta,
         ctx
       ) do
    margin_thresh = Map.get(ctx, :debias_margin, 0.0) || 0.0
    probs = Map.get(ans, "probabilities", %{})

    close_call? =
      margin_thresh > 0.0 and
        length(indexed) >= 2 and
        (ctx.temperature || 0.0) <= 0.0 and
        is_map(probs) and
        case probs |> Map.values() |> Enum.filter(&is_number/1) |> Enum.sort(:desc) do
          [p1, p2 | _] -> p1 - p2 < margin_thresh
          _ -> false
        end

    if close_call? do
      rev_indexed =
        indexed
        |> Enum.reverse()
        |> Enum.with_index()
        |> Enum.map(fn {{orig_k, _val, api_desc, _pretty}, rev_idx} ->
          rev_k = "o" <> String.pad_leading(Integer.to_string(rev_idx), 3, "0")
          {rev_k, orig_k, api_desc}
        end)

      rev_criteria = Map.new(rev_indexed, fn {rk, _ok, api} -> {rk, api} end)
      rev_to_orig = Map.new(rev_indexed, fn {rk, ok, _api} -> {rk, ok} end)

      rev_questions = %{
        qkey => %{"type" => "choice", "instructions" => instructions, "criteria" => rev_criteria}
      }

      case call_api(input, rev_questions, ctx) do
        {:ok, rev_answers, rev_meta, ctx2} ->
          rev_probs_raw = get_in(rev_answers, [qkey, "probabilities"]) || %{}

          rev_probs_by_orig =
            Enum.reduce(rev_probs_raw, %{}, fn {rk, p}, acc ->
              case Map.fetch(rev_to_orig, rk) do
                {:ok, ok} -> Map.put(acc, ok, p)
                :error -> acc
              end
            end)

          avg_probs =
            Map.new(indexed, fn {ok, _v, _api, _p} ->
              p_fwd = Map.get(probs, ok) || 0.0
              p_rev = Map.get(rev_probs_by_orig, ok) || 0.0
              {ok, Float.round((p_fwd + p_rev) / 2.0, 4)}
            end)

          {best_k, _} = Enum.max_by(avg_probs, &elem(&1, 1))
          merged_ans = Map.merge(ans, %{"choice" => best_k, "probabilities" => avg_probs})
          {merged_ans, merge_call_meta(call_meta, rev_meta), ctx2}

        {:error, reason, rev_err_meta, ctx2} ->
          {:error, reason, merge_call_meta(call_meta, rev_err_meta), ctx2}
      end
    else
      {ans, call_meta, ctx}
    end
  end

  defp decode_choice_response(qspec, shared_mode, indexed, by_key, ans, call_meta, ctx, fallback) do
    {raw_key, sampled_non_top?, ctx} = sample_choice_answer(ans, ctx)
    probs = Map.get(ans, "probabilities", %{})

    chosen_key =
      maybe_resolve_pass_vote_split(raw_key, qspec.kind, indexed, by_key, probs, ctx, qspec.proj)

    case Map.fetch(by_key, chosen_key) do
      {:ok, {val, pretty_chosen}} ->
        opt_entries = build_choice_options(indexed, probs, chosen_key)

        trace =
          base_trace(
            qspec.proj,
            ctx,
            qspec.kind,
            pretty_chosen,
            qspec.question,
            :probability,
            call_meta
          )
          |> put_choice_question_key(shared_mode, qspec.qkey, indexed)
          # Keep the display shortlist separate from the full keyed distribution.
          # A human-readable option label is not a unique action identifier.
          |> Map.put(:choice_probabilities, Map.take(probs, Map.keys(by_key)))
          |> Map.put(:chosen_key, chosen_key)
          |> Map.put(:options, Enum.take(opt_entries, 8))
          |> Map.put(:sampled_non_top?, sampled_non_top?)

        {val, trace, ctx}

      :error ->
        {val, ctx2} = fallback.(ctx)

        {val,
         build_fallback_trace(
           qspec.proj,
           ctx2,
           qspec.kind,
           qspec.question,
           "unmatched choice key",
           call_meta
         )
         |> put_choice_question_key(shared_mode, qspec.qkey, indexed), ctx2}
    end
  end

  # Marginalized Act-vs-Pass tie-breaker: when :pass_priority wins argmax ONLY
  # because multiple legal plays split >50% combined Act probability mass, pick
  # the highest-probability non-pass action (exact argmax_{a != pass} P(a | Act)).
  defp maybe_resolve_pass_vote_split(raw_key, :priority, indexed, by_key, probs, ctx, proj)
       when is_map(probs) do
    if Map.get(ctx, :anti_vote_split?, true) and (ctx.temperature || 0.0) <= 0.0 do
      case Map.get(by_key, raw_key) do
        {:pass_priority, _} ->
          p_pass = Map.get(probs, raw_key) || 0.0
          stack_nonempty? = Map.get(proj, :stack, []) != []

          opp_end_step? =
            proj.active_player_id != proj.viewer_id and
              (proj.step || proj.phase) == :end_step

          non_pass =
            indexed
            |> Enum.filter(fn {_k, val, _api, _pretty} -> val != :pass_priority end)
            |> Enum.map(fn {k, val, _api, _pretty} -> {k, val, Map.get(probs, k) || 0.0} end)

          non_pass_sum = Enum.reduce(non_pass, 0.0, fn {_k, _v, p}, acc -> acc + p end)

          case Enum.max_by(non_pass, &elem(&1, 2), fn -> {nil, nil, 0.0} end) do
            {best_k, best_val, best_p} when is_binary(best_k) and p_pass > 0.0 ->
              override? =
                cond do
                  stack_nonempty? ->
                    p_pass < 0.50 and non_pass_sum > p_pass and best_p >= 0.18

                  opp_end_step? ->
                    p_pass < 0.50 and non_pass_sum > p_pass and best_p >= 0.22

                  true ->
                    p_pass <= 0.42 and non_pass_sum > p_pass and best_p >= 0.25 and
                      not own_main_cantrip_while_reactive?(best_val, proj)
                end

              if override?, do: best_k, else: raw_key

            _ ->
              raw_key
          end

        _ ->
          raw_key
      end
    else
      raw_key
    end
  end

  defp maybe_resolve_pass_vote_split(raw_key, kind, indexed, by_key, probs, ctx, _proj)
       when kind in [:attackers, :blockers] and is_map(probs) do
    if Map.get(ctx, :anti_vote_split?, true) and (ctx.temperature || 0.0) <= 0.0 do
      case Map.get(by_key, raw_key) do
        {val, _} when is_map(val) and map_size(val) == 0 ->
          p_passive = Map.get(probs, raw_key) || 0.0

          active =
            indexed
            |> Enum.filter(fn {_k, v, _api, _p} -> is_map(v) and map_size(v) > 0 end)
            |> Enum.map(fn {k, _v, api, _p} -> {k, api, Map.get(probs, k) || 0.0} end)

          min_best =
            cond do
              kind == :attackers and length(active) >= 5 -> 0.14
              kind == :attackers and p_passive <= 0.30 -> 0.15
              kind == :attackers -> 0.22
              true -> 0.20
            end

          active_sum = Enum.reduce(active, 0.0, fn {_k, _api, p}, acc -> acc + p end)

          case Enum.max_by(active, &elem(&1, 2), fn -> {nil, "", 0.0} end) do
            {best_k, best_api, best_p}
            when is_binary(best_k) and p_passive > 0.0 and p_passive < 0.45 and
                   active_sum > 0.55 and best_p >= min_best ->
              api_s = to_string(best_api)

              caution_attack? =
                kind == :attackers and
                  (String.contains?(api_s, "[CAUTION:") or
                     String.contains?(api_s, "lethal crackback"))

              if caution_attack?, do: raw_key, else: best_k

            _ ->
              raw_key
          end

        _ ->
          raw_key
      end
    else
      raw_key
    end
  end

  defp maybe_resolve_pass_vote_split(raw_key, _kind, _indexed, _by_key, _probs, _ctx, _proj),
    do: raw_key

  defp own_main_cantrip_while_reactive?(act, proj) do
    own_main? =
      proj.active_player_id == proj.viewer_id and
        proj.phase in [:precombat_main, :postcombat_main]

    if own_main? do
      by_id = StateFormatter.index_objects(proj)

      case act do
        {:cast_spell, oid, _} -> instant_draw_or_flash?(Map.get(by_id, oid))
        {:cast_spell, oid} -> instant_draw_or_flash?(Map.get(by_id, oid))
        {:activate_ability, oid, ab_id} -> instant_draw_ability?(Map.get(by_id, oid), ab_id)
        _ -> false
      end
    else
      false
    end
  end

  defp answer_partition(%{keys: {yes_key, no_key}}, [], ctx, _fallback) do
    {%{yes_key => [], no_key => []}, nil, ctx}
  end

  defp answer_partition(
         %{proj: proj, input: input, kind: kind, question: question} = qspec,
         cards,
         ctx,
         fallback
       ) do
    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: nil})

    questions =
      Map.new(cards, fn c ->
        {"c_#{card_id(c)}",
         %{
           "type" => "noul",
           "instructions" => "#{qspec.instructions} Card: #{describe_card(c, proj)}"
         }}
      end)

    case call_api(input, questions, ctx) do
      {:ok, answers, call_meta, ctx} ->
        {result_map, headline, subs} = decode_partition_answers(qspec, cards, answers)

        trace =
          base_trace(proj, ctx, kind, headline, question, :yes_no, call_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:sub_decisions, subs)

        {result_map, trace, ctx}

      {:error, reason, err_meta, ctx} ->
        {ans, ctx2} = fallback.(ctx)
        reason_str = inspect(reason)
        subs = build_failed_card_subs(cards, proj, reason_str)

        trace =
          build_fallback_trace(proj, ctx2, kind, question, reason_str, err_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:sub_decisions, subs)

        {ans, trace, ctx2}
    end
  end

  defp decode_partition_answers(
         %{proj: proj, question: question, keys: {yk, nk}, labels: {yl, nl}},
         cards,
         answers
       ) do
    {yes_rev, no_rev, subs_rev} =
      Enum.reduce(cards, {[], [], []}, fn c, {y_acc, n_acc, s_acc} ->
        oid = card_id(c)
        qkey = "c_#{oid}"
        p = clamp_prob(get_in(answers, [qkey, "noul"]))
        keep? = p >= 0.5
        sub = build_partition_sub(pretty_card(c, proj), qkey, p, keep?, {yl, nl})

        if keep?,
          do: {[oid | y_acc], n_acc, [sub | s_acc]},
          else: {y_acc, [oid | n_acc], [sub | s_acc]}
      end)

    yes_list = Enum.reverse(yes_rev)
    no_list = Enum.reverse(no_rev)
    headline = "#{question}: #{length(yes_list)} #{yl}, #{length(no_list)} #{nl}"
    {%{yk => yes_list, nk => no_list}, headline, Enum.reverse(subs_rev)}
  end

  defp build_partition_sub(name, qkey, p, keep?, {yes_lbl, no_lbl}) do
    p_no = Float.round(1.0 - p, 4)

    %{
      subject: name,
      question_key: qkey,
      metric: :yes_no,
      yes_answer: keep?,
      yes_prob: p,
      chosen_label: if(keep?, do: yes_lbl, else: no_lbl),
      top_prob: if(keep?, do: p, else: p_no),
      options: [
        %{label: yes_lbl, prob: p, score: nil, chosen?: keep?},
        %{label: no_lbl, prob: p_no, score: nil, chosen?: not keep?}
      ],
      fallback?: false,
      fallback_reason: nil
    }
  end

  defp pick_k_by_score(%{proj: proj} = qspec, cards, {min_k, max_k}, ctx, fallback) do
    ids = Enum.map(cards, &card_id/1)

    if length(ids) <= min_k do
      {ids, nil, ctx}
    else
      run_pick_k_by_score(qspec, proj, cards, {min_k, max_k}, ctx, fallback)
    end
  end

  defp run_pick_k_by_score(
         %{input: input, kind: kind, question: question} = qspec,
         proj,
         cards,
         {min_k, max_k},
         ctx,
         fallback
       ) do
    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: nil})

    questions =
      Map.new(cards, fn c ->
        {"c_#{card_id(c)}",
         %{
           "type" => "score",
           "instructions" => "#{qspec.instructions} Card: #{describe_card(c, proj)}",
           "criteria" => ["Strongly no", "Lean no", "Neutral", "Lean yes", "Strongly yes"]
         }}
      end)

    case call_api(input, questions, ctx) do
      {:ok, answers, call_meta, ctx} ->
        scored = score_cards(cards, answers, proj)
        verb = Map.get(qspec, :verb, "Choose")

        {chosen_ids, options, subs, headline} =
          finalize_scored_picks(scored, min_k, max_k, 2.2, verb)

        trace =
          base_trace(proj, ctx, kind, headline, question, :score, call_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:options, Enum.take(options, 8))
          |> Map.put(:sub_decisions, subs)

        {chosen_ids, trace, ctx}

      {:error, reason, err_meta, ctx} ->
        {ans, ctx2} = fallback.(ctx)
        reason_str = inspect(reason)
        subs = build_failed_card_subs(cards, proj, reason_str)

        trace =
          build_fallback_trace(proj, ctx2, kind, question, reason_str, err_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:sub_decisions, subs)

        {ans, trace, ctx2}
    end
  end

  defp rank_by_score(
         %{proj: proj, input: input, kind: kind, question: question} = qspec,
         cards,
         ctx,
         fallback
       ) do
    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: kind, current_items: nil})

    questions =
      Map.new(cards, fn c ->
        {"c_#{card_id(c)}",
         %{
           "type" => "score",
           "instructions" => "#{qspec.instructions} Card: #{describe_card(c, proj)}",
           "criteria" => ["Lowest priority", "Low", "Medium", "High", "Top priority"]
         }}
      end)

    case call_api(input, questions, ctx) do
      {:ok, answers, call_meta, ctx} ->
        scored = score_cards(cards, answers, proj)
        ordered_ids = Enum.map(scored, &elem(&1, 0))

        options =
          Enum.map(scored, fn {_id, label, sc, _qkey} ->
            %{label: label, prob: nil, score: sc, chosen?: true}
          end)

        subs =
          scored
          |> Enum.with_index(1)
          |> Enum.map(fn {{_id, label, sc, qkey}, rank} ->
            %{
              subject: label,
              question_key: qkey,
              chosen_label: "##{rank} #{label}",
              top_prob: nil,
              options: [%{label: label, prob: nil, score: sc, chosen?: true}],
              fallback?: false,
              fallback_reason: nil
            }
          end)

        headline = "Top → " <> Enum.map_join(Enum.take(scored, 3), ", ", &elem(&1, 1))

        trace =
          base_trace(proj, ctx, kind, headline, question, :score, call_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:options, Enum.take(options, 8))
          |> Map.put(:sub_decisions, subs)

        {ordered_ids, trace, ctx}

      {:error, reason, err_meta, ctx} ->
        {ans, ctx2} = fallback.(ctx)
        reason_str = inspect(reason)
        subs = build_failed_card_subs(cards, proj, reason_str)

        trace =
          build_fallback_trace(proj, ctx2, kind, question, reason_str, err_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:sub_decisions, subs)

        {ans, trace, ctx2}
    end
  end

  defp score_cards(cards, answers, proj) do
    cards
    |> Enum.map(fn c ->
      oid = card_id(c)
      qkey = "c_#{oid}"
      sc = Float.round(get_in(answers, [qkey, "score"]) * 1.0, 2)
      {oid, pretty_card(c, proj), sc, qkey}
    end)
    |> Enum.sort_by(&(-elem(&1, 2)))
  end

  defp pick_targets_by_score(proj, input, items, {min_k, max_k}, desc, ctx, fallback) do
    ctx = Map.merge(ctx, %{current_proj: proj, current_kind: :targets, current_items: nil})

    questions =
      items
      |> Enum.with_index()
      |> Map.new(fn {{_tgt, api_label, _pretty}, idx} ->
        {"t_#{idx}",
         %{
           "type" => "score",
           "instructions" => "How strongly should you target #{api_label} for (#{desc})?",
           "criteria" => ["Bad target", "Poor", "Neutral", "Good", "Best target"]
         }}
      end)

    case call_api(input, questions, ctx) do
      {:ok, answers, call_meta, ctx} ->
        scored =
          items
          |> Enum.with_index()
          |> Enum.map(fn {{tgt, _api, pretty}, idx} ->
            qkey = "t_#{idx}"
            sc = Float.round(get_in(answers, [qkey, "score"]) * 1.0, 2)
            {tgt, pretty, sc, qkey}
          end)
          |> Enum.sort_by(&(-elem(&1, 2)))

        {chosen_tgts, options, subs, headline} =
          finalize_scored_picks(scored, min_k, max_k, 2.3, "Target")

        trace =
          base_trace(proj, ctx, :targets, headline, "Choose targets (#{desc})", :score, call_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:options, Enum.take(options, 8))
          |> Map.put(:sub_decisions, subs)

        {chosen_tgts, trace, ctx}

      {:error, reason, err_meta, ctx} ->
        {ans, ctx2} = fallback.(ctx)
        reason_str = inspect(reason)

        subs =
          items
          |> Enum.with_index()
          |> Enum.map(fn {{_tgt, _api, pretty}, idx} ->
            build_failed_batch_sub(pretty, "t_#{idx}", reason_str)
          end)

        trace =
          build_fallback_trace(proj, ctx2, :targets, "Choose targets", reason_str, err_meta)
          |> put_batch_question_keys(Enum.map(subs, & &1.question_key))
          |> Map.put(:sub_decisions, subs)

        {ans, trace, ctx2}
    end
  end

  defp finalize_scored_picks(scored, min_k, max_k, threshold, verb) do
    want =
      if min_k == max_k do
        min_k
      else
        above = Enum.count(scored, fn {_id, _label, sc, _qkey} -> sc >= threshold end)
        max(min_k, min(max_k, above))
      end

    picked = Enum.take(scored, want)
    chosen_ids = Enum.map(picked, &elem(&1, 0))
    chosen_set = MapSet.new(chosen_ids)

    options =
      Enum.map(scored, fn {id, label, sc, _qkey} ->
        %{label: label, prob: nil, score: sc, chosen?: MapSet.member?(chosen_set, id)}
      end)

    subs =
      Enum.map(scored, fn {id, label, sc, qkey} ->
        chosen? = MapSet.member?(chosen_set, id)

        %{
          subject: label,
          question_key: qkey,
          chosen_label: if(chosen?, do: "#{verb} #{label}", else: "Skip #{label}"),
          top_prob: nil,
          options: [%{label: label, prob: nil, score: sc, chosen?: chosen?}],
          fallback?: false,
          fallback_reason: nil
        }
      end)

    chosen_names = Enum.map_join(picked, ", ", &elem(&1, 1))
    headline = if chosen_names == "", do: "None", else: "#{verb} #{chosen_names}"
    {chosen_ids, options, subs, headline}
  end

  defp build_failed_card_subs(cards, proj, reason_str) do
    Enum.map(cards, fn c ->
      build_failed_batch_sub(pretty_card(c, proj), "c_#{card_id(c)}", reason_str)
    end)
  end

  defp build_failed_batch_sub(subject, qkey, reason_str) do
    %{
      subject: subject,
      question_key: qkey,
      chosen_label: "Fallback to heuristic",
      top_prob: nil,
      options: [],
      fallback?: true,
      fallback_reason: reason_str
    }
  end

  # --- Heuristic / Demo Backend ---

  defp heuristic_prompt(
         proj,
         %{kind: kind, payment_bounds: %{kind: kind} = bounds} = prompt,
         _events,
         ctx
       )
       when kind in [:choose_x, :choose_squad] do
    {bounded_heuristic_fallback_answer(kind, proj, prompt, bounds), ctx}
  end

  defp heuristic_prompt(proj, %{kind: :pay_optional_cost} = prompt, events, ctx) do
    case PaymentBounds.optional_amount_spec(prompt) do
      {:ok, spec} -> {Map.get(spec, :default_decline, false), ctx}
      :error -> Heuristic.answer_prompt(proj, prompt, events, ctx)
    end
  end

  defp heuristic_prompt(proj, prompt, events, ctx) do
    {answer, ctx} = Heuristic.answer_prompt(proj, prompt, events, ctx)

    case prompt do
      %{kind: :declare_blockers, choice_spec: {:combat_assign, offer}} ->
        {Preme.Combat.repair_partial_plan(offer, answer), ctx}

      _ ->
        {answer, ctx}
    end
  end

  defp answer_prompt_heuristic(
         proj,
         %{kind: kind, payment_bounds: %{kind: kind} = bounds} = prompt,
         _recent_events,
         ctx
       )
       when kind in [:choose_x, :choose_squad] do
    answer_bounded_numeric_heuristic(kind, proj, prompt, bounds, ctx)
  end

  defp answer_prompt_heuristic(proj, %{kind: :pay_optional_cost} = prompt, recent_events, ctx) do
    case PaymentBounds.optional_amount_spec(prompt) do
      {:ok, spec} ->
        answer_optional_x_heuristic(proj, prompt, spec, ctx)

      :error ->
        answer_default_heuristic(proj, :pay_optional_cost, prompt, recent_events, ctx)
    end
  end

  defp answer_prompt_heuristic(proj, %{kind: kind} = prompt, recent_events, ctx) do
    answer_default_heuristic(proj, kind, prompt, recent_events, ctx)
  end

  defp answer_default_heuristic(proj, kind, prompt, recent_events, ctx) do
    t0 = System.monotonic_time(:millisecond)
    {ans, next_ctx} = heuristic_prompt(proj, prompt, recent_events, ctx)
    dt = max(System.monotonic_time(:millisecond) - t0, 1)

    headline = format_prompt_answer_headline(kind, ans, proj)
    question = Map.get(prompt, :message) || format_kind(kind)

    trace =
      base_trace(proj, next_ctx, kind, headline, question, :heuristic, %{
        latency_ms: dt,
        input_tokens: 0
      })
      |> Map.put(:options, [%{label: headline, prob: nil, score: nil, chosen?: true}])

    {ans, trace, next_ctx}
  end

  defp build_heuristic_choice_trace(proj, kind, question, items, chosen, ctx) do
    chosen_pretty =
      Enum.find_value(items, pretty_legal_action(chosen, proj), fn {act, _api, pretty} ->
        if act == chosen, do: pretty
      end)

    options =
      items
      |> Enum.take(8)
      |> Enum.map(fn {act, _api, pretty} ->
        %{label: pretty, prob: nil, score: nil, chosen?: act == chosen}
      end)

    base_trace(proj, ctx, kind, chosen_pretty, question, :heuristic, %{
      latency_ms: 1,
      input_tokens: 0
    })
    |> Map.put(:options, options)
  end

  defp fallback_with_trace(proj, kind, question, ctx, fallback) do
    {ans, ctx2} = fallback.(ctx)
    headline = format_prompt_answer_headline(kind, ans, proj)

    trace =
      base_trace(proj, ctx2, kind, headline, question, :heuristic, %{
        latency_ms: 0,
        input_tokens: 0
      })
      |> Map.put(:options, [%{label: headline, prob: nil, score: nil, chosen?: true}])
      |> Map.put(:fallback?, true)
      |> Map.put(:fallback_reason, "heuristic prompt handler")

    {ans, trace, ctx2}
  end

  defp combine_traces(proj, ctx, kind, question, parts) when is_list(parts) do
    present = Enum.filter(parts, fn {_subject, trace} -> is_map(trace) end)

    case present do
      [] ->
        nil

      [{_subject, single}] ->
        single

      many ->
        subs =
          Enum.flat_map(many, fn {subject, trace} -> trace_to_sub_decisions(subject, trace) end)

        call_meta =
          Enum.reduce(many, %{latency_ms: 0, input_tokens: 0, prompt_requests: []}, fn {subject,
                                                                                        t},
                                                                                       acc ->
            tagged_reqs =
              t
              |> Map.get(:prompt_requests, [])
              |> Enum.map(fn req ->
                if is_nil(Map.get(req, :label)), do: Map.put(req, :label, subject), else: req
              end)

            %{
              latency_ms: acc.latency_ms + Map.get(t, :latency_ms, 0),
              input_tokens: acc.input_tokens + Map.get(t, :input_tokens, 0),
              prompt_requests: acc.prompt_requests ++ tagged_reqs
            }
          end)

        fallback? = Enum.any?(many, fn {_, t} -> Map.get(t, :fallback?, false) end)

        fallback_reason =
          if fallback? do
            many
            |> Enum.filter(fn {_, t} -> Map.get(t, :fallback?, false) end)
            |> Enum.map(fn {_, t} -> Map.get(t, :fallback_reason) end)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> Enum.join("; ")
            |> case do
              "" -> "fallback"
              reason -> reason
            end
          else
            nil
          end

        non_fallback = Enum.reject(many, fn {_, t} -> Map.get(t, :fallback?, false) end)

        metric =
          cond do
            non_fallback == [] -> :heuristic
            Enum.any?(non_fallback, fn {_, t} -> t.metric == :probability end) -> :probability
            true -> non_fallback |> hd() |> elem(1) |> Map.get(:metric, :probability)
          end

        headline =
          if non_fallback == [] do
            "Fallback to heuristic"
          else
            Enum.map_join(many, "; ", fn {_subject, t} -> t.headline end)
          end

        sampled_non_top? =
          Enum.any?(many, fn {_, t} -> Map.get(t, :sampled_non_top?, false) end)

        base_trace(proj, ctx, kind, headline, question, metric, call_meta)
        |> Map.put(:sub_decisions, subs)
        |> Map.put(:sampled_non_top?, sampled_non_top?)
        |> Map.put(:fallback?, fallback?)
        |> Map.put(:fallback_reason, fallback_reason)
    end
  end

  defp trace_to_sub_decisions(subject, trace) do
    case Map.get(trace, :sub_decisions, []) do
      [_ | _] = existing_subs ->
        existing_subs

      _ ->
        options = Map.get(trace, :options, [])
        chosen = Enum.find(options, & &1.chosen?)

        sub = %{
          subject: subject || trace.question,
          kind: Map.get(trace, :kind),
          metric: Map.get(trace, :metric),
          chosen_label: (chosen && chosen.label) || trace.headline,
          top_prob: chosen && chosen.prob,
          options: options,
          fallback?: Map.get(trace, :fallback?, false),
          fallback_reason: Map.get(trace, :fallback_reason)
        }

        sub =
          case Map.fetch(trace, :question_key) do
            {:ok, qkey} when is_binary(qkey) -> Map.put(sub, :question_key, qkey)
            _ -> sub
          end

        sub =
          case Map.fetch(trace, :question_keys) do
            {:ok, qkeys} when is_list(qkeys) -> Map.put(sub, :question_keys, qkeys)
            _ -> sub
          end

        sub =
          case Map.fetch(trace, :choice_probabilities) do
            {:ok, probs} -> Map.put(sub, :choice_probabilities, probs)
            :error -> sub
          end

        sub =
          case Map.fetch(trace, :chosen_key) do
            {:ok, key} -> Map.put(sub, :chosen_key, key)
            :error -> sub
          end

        sub =
          case Map.fetch(trace, :yes_answer) do
            {:ok, ans} when is_boolean(ans) -> Map.put(sub, :yes_answer, ans)
            _ -> sub
          end

        sub =
          case Map.fetch(trace, :yes_prob) do
            {:ok, prob} -> Map.put(sub, :yes_prob, prob)
            :error -> sub
          end

        [sub]
    end
  end

  defp build_sequential_fallback_trace(
         proj,
         ctx,
         kind,
         question,
         failed_subject,
         failed_qkey,
         subs_rev,
         call_meta,
         reason
       ) do
    reason_str = inspect(reason)

    failed_sub = %{
      subject: failed_subject,
      question_key: failed_qkey,
      chosen_label: "Fallback to heuristic",
      top_prob: nil,
      options: [],
      fallback?: true,
      fallback_reason: reason_str
    }

    base_trace(proj, ctx, kind, "Fallback to heuristic", question, :heuristic, call_meta)
    |> Map.put(:sub_decisions, Enum.reverse([failed_sub | subs_rev]))
    |> Map.put(:fallback?, true)
    |> Map.put(:fallback_reason, reason_str)
  end

  defp build_fallback_trace(
         proj,
         ctx,
         kind,
         question,
         reason,
         call_meta \\ %{latency_ms: 0, input_tokens: 0, prompt_requests: []}
       ) do
    base_trace(proj, ctx, kind, "Fallback to heuristic", question, :heuristic, call_meta)
    |> Map.put(:fallback?, true)
    |> Map.put(:fallback_reason, reason)
  end

  defp base_trace(proj, ctx, kind, headline, question, metric, call_meta) do
    %{
      summoning_sick_ids:
        for(c <- Map.get(proj, :battlefield, []), c[:summoning_sick?], do: c.object_id),
      player_id: proj.viewer_id,
      player_name: ctx.player_name,
      backend: ctx.backend,
      model: ctx.model,
      deck_name: ctx.deck_name,
      turn: Map.get(proj, :turn_number, 0),
      phase: Map.get(proj, :phase),
      step: Map.get(proj, :step) || Map.get(proj, :phase),
      kind: kind,
      headline: headline,
      question: question,
      metric: metric,
      options: [],
      sub_decisions: [],
      prompt_requests: Map.get(call_meta, :prompt_requests, []),
      latency_ms: Map.get(call_meta, :latency_ms, 0),
      input_tokens: Map.get(call_meta, :input_tokens, 0),
      sampled_non_top?: false,
      fallback?: false,
      fallback_reason: nil
    }
  end

  defp build_choice_options(indexed, probs, chosen_key) do
    options =
      Enum.map(indexed, fn {key, _val, _api, pretty} ->
        prob =
          case Map.get(probs, key) do
            p when is_number(p) -> clamp_prob(p)
            _ -> nil
          end

        %{label: pretty, prob: prob, score: nil, chosen?: key == chosen_key}
      end)

    if Enum.any?(options, &(not is_nil(&1.prob))) do
      Enum.sort_by(options, &(-(&1.prob || 0.0)))
    else
      Enum.sort_by(options, &if(&1.chosen?, do: 0, else: 1))
    end
  end

  # --- Probability Sampling ---

  defp sample_choice_answer(
         %{"probabilities" => probs} = ans,
         %{temperature: temp, rng: rng} = ctx
       )
       when is_map(probs) and map_size(probs) > 0 do
    top_key = probs |> Enum.max_by(&elem(&1, 1)) |> elem(0)

    if temp <= 0.05 do
      {top_key, false, ctx}
    else
      {chosen, next_rng} = weighted_sample(probs, temp, rng, Map.get(ans, "choice") || top_key)
      {chosen, chosen != top_key, %{ctx | rng: next_rng}}
    end
  end

  defp sample_choice_answer(ans, ctx), do: {Map.get(ans, "choice"), false, ctx}

  defp weighted_sample(probs, temp, rng, fallback_key) do
    inv_t = 1.0 / temp
    weighted = Enum.map(probs, fn {k, p} -> {k, :math.pow(max(p, 1.0e-6), inv_t)} end)
    total = Enum.reduce(weighted, 0.0, fn {_k, w}, acc -> acc + w end)
    {u, next_rng} = :rand.uniform_s(rng)
    target = u * total

    chosen =
      Enum.reduce_while(weighted, 0.0, fn {k, w}, acc ->
        next = acc + w
        if next >= target, do: {:halt, k}, else: {:cont, next}
      end)

    {if(is_binary(chosen), do: chosen, else: fallback_key), next_rng}
  end

  # --- Local ML Scorer & HTTP Transport (Jev & Gemini Decision) ---

  defp call_api(input, questions, ctx, attempt \\ 1)

  defp call_api(input, questions, %{backend: :local, local_scorer: scorer} = ctx, _attempt)
       when is_function(scorer, 1) do
    t0 = System.monotonic_time(:millisecond)

    req = %{
      observation: input,
      questions: questions,
      proj: Map.get(ctx, :current_proj),
      kind: Map.get(ctx, :current_kind),
      items: Map.get(ctx, :current_items),
      determinize_fn: Map.get(ctx, :determinize_fn),
      ctx: ctx
    }

    prompt_req = %{
      offered_actions: for({key, action, _, _} <- req.items || [], do: {key, action}),
      field: questions |> Map.keys() |> List.first() || "local",
      model: ctx.model,
      observation: input,
      questions: questions,
      label: nil
    }

    case invoke_scorer(scorer, req) do
      {:ok, answers} when is_map(answers) ->
        elapsed = System.monotonic_time(:millisecond) - t0

        meta = %{
          latency_ms: elapsed,
          input_tokens: 0,
          prompt_requests: [prompt_req]
        }

        validate_answers(questions, answers, meta, record_call(ctx, 0, elapsed))

      {:error, reason} ->
        elapsed = System.monotonic_time(:millisecond) - t0

        meta = %{
          latency_ms: elapsed,
          input_tokens: 0,
          prompt_requests: [prompt_req]
        }

        {:error, reason, meta, bump_api_error(ctx, reason)}
    end
  end

  defp call_api(input, questions, ctx, attempt) do
    {endpoint, payload, auth_header} = build_api_request(ctx, input, questions)
    body = JSON.encode!(payload)
    est_tokens = max(div(byte_size(body), 4), 100)
    pace_wait(ctx.pacer_pid, est_tokens)

    headers = [
      auth_header,
      {~c"content-type", ~c"application/json"},
      {~c"connection", ~c"close"}
    ]

    t0 = System.monotonic_time(:millisecond)
    response = perform_http_post(ctx.http_fun, endpoint, headers, body)
    dt = System.monotonic_time(:millisecond) - t0
    handle_api_response(response, dt, est_tokens, input, questions, ctx, attempt)
  end

  defp invoke_scorer(scorer, req) do
    case scorer.(req) do
      {:ok, answers} when is_map(answers) -> {:ok, answers}
      {:error, reason} -> {:error, shorten_scorer_error(reason)}
      _ -> {:error, :invalid_scorer_reply}
    end
  rescue
    e -> {:error, {:scorer_exception, truncate_reason(Exception.message(e))}}
  catch
    :exit, reason -> {:error, {:scorer_exit, summarize_exit_reason(reason)}}
    :throw, value -> {:error, {:scorer_throw, summarize_scorer_term(value)}}
  end

  defp summarize_exit_reason({kind, {mod, fun, _args}})
       when is_atom(kind) and is_atom(mod) and is_atom(fun),
       do: {kind, {mod, fun}}

  defp summarize_exit_reason({:timeout, _}), do: :timeout
  defp summarize_exit_reason(atom) when is_atom(atom), do: atom
  defp summarize_exit_reason(other), do: summarize_scorer_term(other)

  defp shorten_scorer_error(reason) when is_atom(reason), do: reason
  defp shorten_scorer_error(reason) when is_binary(reason), do: truncate_reason(reason)

  defp shorten_scorer_error({tag, detail}) when is_atom(tag),
    do: {tag, summarize_scorer_term(detail)}

  defp shorten_scorer_error(other), do: summarize_scorer_term(other)

  defp summarize_scorer_term(atom) when is_atom(atom), do: atom
  defp summarize_scorer_term(str) when is_binary(str), do: truncate_reason(str)

  defp summarize_scorer_term(term) do
    term
    |> inspect(limit: 5, printable_limit: 80)
    |> truncate_reason()
  end

  defp truncate_reason(str) when is_binary(str) do
    if String.length(str) > @max_scorer_reason_len do
      String.slice(str, 0, @max_scorer_reason_len - 1) <> "…"
    else
      str
    end
  end

  # Validate the whole batch before ranking or combining any answers.
  defp validate_answers(questions, answers, meta, ctx) do
    case Enum.find(questions, fn {key, q} ->
           not (is_map(answers) and PremeAgents.Decision.valid_answer?(q, answers[key]))
         end) do
      nil ->
        requests =
          Enum.map(
            meta.prompt_requests,
            &Map.put(&1, :answers, Map.take(answers, Map.keys(questions)))
          )

        {:ok, answers, %{meta | prompt_requests: requests}, ctx}

      {key, _} ->
        reason = {:invalid_answer, key}
        {:error, reason, meta, bump_api_error(ctx, reason)}
    end
  end

  defp build_api_request(%{backend: :jev} = ctx, input, questions) do
    {@jev_endpoint, %{"model" => ctx.model, "state" => input, "questions" => questions},
     {~c"authorization", String.to_charlist("Bearer " <> to_string(ctx.api_key))}}
  end

  defp build_api_request(%{backend: :gemini} = ctx, input, questions) do
    {@gemini_endpoint, %{"model" => ctx.model, "input" => input, "questions" => questions},
     {~c"x-goog-api-key", String.to_charlist(to_string(ctx.api_key))}}
  end

  defp http_prompt_request(ctx, input, questions) do
    %{
      field: if(ctx.backend == :jev, do: "state", else: "input"),
      model: ctx.model,
      observation: input,
      questions: questions,
      label: nil
    }
  end

  defp failed_http_meta(ctx, dt, input, questions) do
    %{
      latency_ms: dt,
      input_tokens: 0,
      prompt_requests: [http_prompt_request(ctx, input, questions)]
    }
  end

  defp handle_api_response(
         {:ok, {200, _h, resp_body}},
         dt,
         est_tokens,
         input,
         questions,
         ctx,
         _att
       ) do
    case JSON.decode(resp_body) do
      {:ok, decoded} when is_map(decoded) ->
        usage = if is_map(decoded["usage"]), do: decoded["usage"], else: %{}

        tokens =
          Map.get(usage, "total_input_tokens") || Map.get(usage, "input_tokens") || est_tokens

        pace_record(ctx.pacer_pid, tokens)
        ctx = record_call(ctx, tokens, dt)

        call_meta = %{
          latency_ms: dt,
          input_tokens: tokens,
          prompt_requests: [http_prompt_request(ctx, input, questions)]
        }

        validate_answers(questions, decoded["answers"], call_meta, ctx)

      _ ->
        {:error, :invalid_json, failed_http_meta(ctx, dt, input, questions),
         bump_api_error(ctx, :invalid_json)}
    end
  end

  defp handle_api_response(
         {:ok, {429, resp_headers, resp_body}},
         dt,
         _est,
         input,
         questions,
         ctx,
         attempt
       )
       when attempt < 5 do
    retry_sec = Enum.find_value(resp_headers, &parse_retry_after_header/1)
    err = {:http, 429, String.slice(to_string(resp_body), 0, 160)}

    if is_integer(retry_sec) and retry_sec > 60 do
      # Daily/long quota exhaustion (e.g. Retry-After: 50000s): fail fast instead of hanging!
      {:error, err, failed_http_meta(ctx, dt, input, questions), bump_api_error(ctx, err)}
    else
      wait_ms =
        if is_integer(retry_sec), do: retry_sec * 1_000, else: min(attempt * 5_000, 20_000)

      Process.sleep(wait_ms)
      call_api(input, questions, bump_retry(ctx, err), attempt + 1)
    end
  end

  defp handle_api_response(
         {:ok, {status, _h, resp_body}},
         _dt,
         _est,
         input,
         questions,
         ctx,
         attempt
       )
       when status in [500, 502, 503, 504] and attempt < 4 do
    Process.sleep(attempt * 800)
    err = {:http, status, String.slice(to_string(resp_body), 0, 120)}
    call_api(input, questions, bump_retry(ctx, err), attempt + 1)
  end

  defp handle_api_response({:ok, {status, _h, resp_body}}, dt, _est, input, questions, ctx, _att) do
    err = {:http, status, String.slice(to_string(resp_body), 0, 120)}
    {:error, err, failed_http_meta(ctx, dt, input, questions), bump_api_error(ctx, err)}
  end

  defp handle_api_response({:error, reason}, _dt, _est, input, questions, ctx, attempt)
       when attempt < 3 do
    Process.sleep(attempt * 500)
    call_api(input, questions, bump_retry(ctx, {:transport, reason}), attempt + 1)
  end

  defp handle_api_response({:error, reason}, dt, _est, input, questions, ctx, _attempt) do
    {:error, {:transport, reason}, failed_http_meta(ctx, dt, input, questions),
     bump_api_error(ctx, {:transport, reason})}
  end

  defp perform_http_post(http_fun, endpoint, headers, body) when is_function(http_fun, 3) do
    http_fun.(endpoint, headers, body)
  end

  defp perform_http_post(nil, endpoint, headers, body) do
    http_opts = [
      timeout: 15_000,
      connect_timeout: 6_000,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]

    case :httpc.request(:post, {endpoint, headers, ~c"application/json", body}, http_opts,
           body_format: :binary
         ) do
      {:ok, {{_ver, status, _reason}, resp_headers, resp_body}} ->
        {:ok, {status, resp_headers, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp pace_wait(nil, _est_tokens), do: :ok

  defp pace_wait(pacer_pid, est_tokens) do
    wait_ms =
      Agent.get_and_update(pacer_pid, fn %{limit: limit, window: win} = st ->
        now = System.monotonic_time(:millisecond)
        cutoff = now - 60_500
        pruned = Enum.filter(win, fn {ts, _t} -> ts > cutoff end)
        used = Enum.reduce(pruned, 0, fn {_ts, t}, acc -> acc + t end)

        if used + est_tokens <= limit or pruned == [] do
          {0, %{st | window: pruned}}
        else
          {oldest_ts, _} = List.last(pruned)
          {max(oldest_ts + 60_500 - now, 250), %{st | window: pruned}}
        end
      end)

    if wait_ms > 0 do
      Process.sleep(min(wait_ms, 5_000))
      pace_wait(pacer_pid, est_tokens)
    else
      :ok
    end
  end

  defp pace_record(nil, _tokens), do: :ok

  defp pace_record(pacer_pid, tokens) do
    now = System.monotonic_time(:millisecond)

    Agent.update(pacer_pid, fn %{window: win} = st ->
      cutoff = now - 60_500
      pruned = Enum.filter(win, fn {ts, _t} -> ts > cutoff end)
      %{st | window: [{now, tokens} | pruned]}
    end)
  end

  defp parse_retry_after_header({k, v}) do
    if String.downcase(to_string(k)) == "retry-after" do
      case Integer.parse(String.trim(to_string(v))) do
        {s, _} when s > 0 -> s
        _ -> nil
      end
    end
  end

  defp record_call(%{stats: s} = ctx, tokens, dt) do
    %{
      ctx
      | stats: %{
          s
          | api_calls: s.api_calls + 1,
            input_tokens: s.input_tokens + tokens,
            total_latency_ms: s.total_latency_ms + dt
        }
    }
  end

  defp bump_retry(%{stats: s} = ctx, err),
    do: %{ctx | stats: %{s | retries: s.retries + 1, last_error: err}}

  defp bump_api_error(%{stats: s} = ctx, err),
    do: %{ctx | stats: %{s | api_errors: s.api_errors + 1, last_error: err}}

  defp bump_fallback(%{stats: s} = ctx), do: %{ctx | stats: %{s | fallbacks: s.fallbacks + 1}}

  # --- Human-Readable Display Labels ---

  defp pretty_legal_action(:pass_priority, _proj), do: "Pass priority"

  defp pretty_legal_action({:play_land, oid}, proj),
    do: pretty_legal_action({:play_land, oid, %{}}, proj)

  defp pretty_legal_action({:play_land, oid, opts}, proj) when is_map(opts) do
    obj = StateFormatter.find_object(proj, oid)
    name = pretty_obj_name(obj, oid)
    face_part = pretty_face_label(obj, Map.get(opts, :face), false)
    with_part = pretty_with_label(proj, Map.get(opts, :with))
    "Play #{name}#{face_part}#{with_part}"
  end

  defp pretty_legal_action({:play_land, oid, _opts}, proj),
    do: "Play #{pretty_obj_name(StateFormatter.find_object(proj, oid), oid)}"

  defp pretty_legal_action({:cast_spell, oid}, proj),
    do: pretty_legal_action({:cast_spell, oid, %{}}, proj)

  defp pretty_legal_action({:cast_spell, oid, opts}, proj) when is_map(opts) do
    obj = StateFormatter.find_object(proj, oid)
    name = pretty_obj_name(obj, oid)
    base = format_cast_label(name, cast_method(opts))
    face_part = pretty_face_label(obj, Map.get(opts, :face), true)
    extra_part = pretty_extra_label(Map.get(opts, :extra))
    as_part = if as_val = Map.get(opts, :as), do: " as #{as_val}", else: ""
    with_part = pretty_with_label(proj, Map.get(opts, :with))
    "#{base}#{face_part}#{extra_part}#{as_part}#{with_part}"
  end

  defp pretty_legal_action({:cast_spell, oid, opts}, proj) do
    name = pretty_obj_name(StateFormatter.find_object(proj, oid), oid)
    format_cast_label(name, cast_method(opts))
  end

  defp pretty_legal_action({:activate_ability, oid, ab_id}, proj) do
    obj = StateFormatter.find_object(proj, oid)
    name = pretty_obj_name(obj, oid)
    format_activate_label(name, find_ability_text(obj, ab_id))
  end

  defp pretty_legal_action(action, proj), do: StateFormatter.describe_legal_action(action, proj)

  defp cast_method(opts) when is_map(opts), do: Map.get(opts, :using) || Map.get(opts, :method)

  defp cast_method(opts) when is_list(opts),
    do: Keyword.get(opts, :using) || Keyword.get(opts, :method)

  defp cast_method(_), do: nil

  defp format_cast_label(name, :flashback), do: "Flashback #{name}"
  defp format_cast_label(name, :morph), do: "Cast #{name} (Morph {3})"
  defp format_cast_label(name, :megamorph), do: "Cast #{name} (Megamorph {3})"
  defp format_cast_label(name, :disguise), do: "Cast #{name} (Disguise {3})"
  defp format_cast_label(name, :alternative), do: "Cast #{name} (alt cost)"
  defp format_cast_label(name, :without_paying), do: "Cast #{name} (free)"

  defp format_cast_label(name, method) when is_atom(method) and method not in [nil, :normal],
    do: "Cast #{name} (via #{method})"

  defp format_cast_label(name, _), do: "Cast #{name}"

  defp pretty_face_label(_obj, faces, true) when is_list(faces) and length(faces) > 1,
    do: " (fused)"

  defp pretty_face_label(obj, face, _spell?) when is_integer(face) and face > 1 do
    case obj && is_list(obj[:names]) && Enum.at(obj[:names], face - 1) do
      fname when is_binary(fname) and fname != "" -> " (face #{face}: #{fname})"
      _ -> " (face #{face})"
    end
  end

  defp pretty_face_label(%{names: [f1, _ | _]}, face, true)
       when face in [nil, 1] and is_binary(f1) and f1 != "" do
    " (face 1: #{f1})"
  end

  defp pretty_face_label(_, _, _), do: ""

  defp pretty_extra_label(list) when is_list(list) and list != [],
    do: " + #{Enum.join(list, ",")}"

  defp pretty_extra_label(_), do: ""

  defp pretty_with_label(_proj, nil), do: ""

  defp pretty_with_label(proj, with_oid) do
    case StateFormatter.find_object(proj, with_oid) do
      %{name: name} when is_binary(name) and name != "" -> " with #{name} [##{with_oid}]"
      _ -> " with ##{with_oid}"
    end
  end

  defp find_ability_text(%{abilities: abs}, ab_id) when is_list(abs) do
    Enum.find_value(abs, fn ab -> if Map.get(ab, :id) == ab_id, do: Map.get(ab, :text) end)
  end

  defp find_ability_text(_, _), do: nil

  defp format_activate_label(name, ab_text) when is_binary(ab_text) and ab_text != "" do
    short = String.slice(ab_text, 0, 56)
    suffix = if String.length(ab_text) > 56, do: "…", else: ""
    "Activate #{name}: #{short}#{suffix}"
  end

  defp format_activate_label(name, _), do: "Activate #{name}"

  defp pretty_obj_name(%{name: name, power: p, toughness: t}, _oid)
       when is_binary(name) and is_integer(p) and is_integer(t),
       do: "#{name} (#{p}/#{t})"

  defp pretty_obj_name(%{name: name}, _oid) when is_binary(name) and name != "", do: name
  defp pretty_obj_name(_, oid), do: "Card ##{oid}"

  defp pretty_card(%{name: name, zone: :battlefield, tapped?: true}, _proj)
       when is_binary(name) and name != "",
       do: "#{name} [tapped]"

  defp pretty_card(%{name: name}, _proj) when is_binary(name) and name != "", do: name

  defp pretty_card(oid, proj) when is_integer(oid) do
    case StateFormatter.find_object(proj, oid) do
      %{zone: :battlefield, tapped?: true} = obj -> "#{pretty_obj_name(obj, oid)} [tapped]"
      obj -> pretty_obj_name(obj, oid)
    end
  end

  defp pretty_card(other, _proj), do: inspect(other)

  defp pretty_target({:player, pid}, proj) do
    case Map.get(proj.players, pid) do
      %{name: name, life: life} -> "#{name} (#{life} life)"
      _ -> to_string(pid)
    end
  end

  defp pretty_target({:object, oid}, proj) do
    case StateFormatter.find_object(proj, oid) do
      %{zone: :battlefield, tapped?: true} = obj -> "#{pretty_obj_name(obj, oid)} [tapped]"
      obj -> pretty_obj_name(obj, oid)
    end
  end

  defp pretty_target(other, _proj), do: inspect(other)

  defp describe_card(%{object_id: _} = card, _proj),
    do: ModelContext.format_object(card, Map.get(card, :zone) == :battlefield)

  defp describe_card(oid, proj) when is_integer(oid) do
    case StateFormatter.find_object(proj, oid) do
      nil -> "Card ##{oid}"
      obj -> ModelContext.format_object(obj, Map.get(obj, :zone) == :battlefield)
    end
  end

  defp describe_card_without_cost(%{object_id: _} = card, _proj) do
    card |> Map.put(:mana_cost, nil) |> ModelContext.format_object(false)
  end

  defp describe_card_without_cost(oid, proj) when is_integer(oid) do
    case StateFormatter.find_object(proj, oid) do
      nil -> "Card ##{oid}"
      obj -> obj |> Map.put(:mana_cost, nil) |> ModelContext.format_object(false)
    end
  end

  defp pretty_legend_candidate(card, proj) do
    obj = if is_map(card), do: card, else: StateFormatter.find_object(proj, card)
    base = pretty_card(card, proj)

    counter_tags =
      case obj && Map.get(obj, :counters) do
        map when is_map(map) and map_size(map) > 0 ->
          map
          |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
          |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
          |> Enum.map(fn {k, v} -> "#{v}x #{k}" end)

        _ ->
          []
      end

    flags =
      counter_tags
      |> then(
        &if(obj && is_integer(Map.get(obj, :attached_to)), do: &1 ++ ["equipped"], else: &1)
      )
      |> then(&if(obj && Map.get(obj, :tapped?, false), do: &1 ++ ["tapped"], else: &1))
      |> then(&if(obj && Map.get(obj, :summoning_sick?, false), do: &1 ++ ["sick"], else: &1))

    if flags == [], do: base, else: "#{base} [#{Enum.join(flags, ", ")}]"
  end

  defp format_pay_label(cost) when is_binary(cost) do
    trimmed = String.trim(cost)

    if String.starts_with?(String.downcase(trimmed), "pay "),
      do: trimmed,
      else: "Pay #{trimmed}"
  end

  defp format_pay_label(other), do: "Pay #{other}"

  defp affordable_x_bounds(proj, opts, min_x, avail) do
    obj = find_choose_x_source(proj, opts)

    case obj && Map.get(obj, :mana_cost) do
      cost when is_map(cost) ->
        x_count = Map.get(cost, :X, 0)

        if is_integer(x_count) and x_count >= 1 do
          fixed = fixed_mana_cost(cost)
          aff = max(min_x, div(max(avail - fixed, 0), x_count))
          {aff, " and this spell costs #{ManaCost.format(cost)}"}
        else
          {max(min_x, avail), ""}
        end

      _ ->
        {max(min_x, avail), ""}
    end
  end

  defp find_choose_x_source(proj, opts) do
    oid =
      Map.get(opts, :source_object_id) || Map.get(opts, :spell_id) || Map.get(opts, :object_id)

    cond do
      is_integer(oid) ->
        StateFormatter.find_object(proj, oid)

      is_binary(Map.get(opts, :source_name)) ->
        name = opts.source_name
        hand = get_in(proj, [:players, proj.viewer_id, :hand]) || []
        stack = Map.get(proj, :stack, [])
        Enum.find(stack ++ List.wrap(hand), &(is_map(&1) and Map.get(&1, :name) == name))

      true ->
        nil
    end
  end

  defp fixed_mana_cost(cost) do
    Enum.reduce(cost, 0, fn
      {:X, _}, acc -> acc
      {{:hybrid_2, _}, n}, acc when is_integer(n) -> acc + n
      {_k, n}, acc when is_integer(n) -> acc + n
      _, acc -> acc
    end)
  end

  defp describe_target({:player, pid}, proj) do
    tag = if pid == proj.viewer_id, do: "YOU", else: "OPPONENT"
    life = get_in(proj.players, [pid, :life])
    "Player #{pid} (#{tag}, life=#{life})"
  end

  defp describe_target({:object, oid}, proj) do
    case StateFormatter.find_object(proj, oid) do
      nil ->
        "Object ##{oid}"

      obj ->
        owner_tag = if obj.controller_id == proj.viewer_id, do: "YOUR", else: "OPP's"
        "#{owner_tag} #{ModelContext.format_object(obj, obj.zone == :battlefield)}"
    end
  end

  defp describe_target(other, _proj), do: inspect(other)

  defp format_prompt_answer_headline(:choose_starting_player, pid, proj),
    do: if(pid == proj.viewer_id, do: "Play first", else: "Draw first")

  defp format_prompt_answer_headline(:mulligan_decision, :keep, _proj), do: "Keep hand"
  defp format_prompt_answer_headline(:mulligan_decision, :mulligan, _proj), do: "Mulligan"

  defp format_prompt_answer_headline(:declare_attackers, map, _proj) when is_map(map),
    do: if(map_size(map) == 0, do: "No attackers", else: "Attack with #{map_size(map)}")

  defp format_prompt_answer_headline(:declare_blockers, map, _proj) when is_map(map),
    do: if(map_size(map) == 0, do: "No blocks", else: "Block with #{map_size(map)}")

  defp format_prompt_answer_headline(:choose_targets, targets, proj) when is_list(targets) do
    if targets == [],
      do: "No targets",
      else: "Target " <> Enum.map_join(targets, ", ", &pretty_target(&1, proj))
  end

  defp format_prompt_answer_headline(:choose_x, n, _proj) when is_integer(n), do: "X = #{n}"
  defp format_prompt_answer_headline(:choose_x, :cancel, _proj), do: "Cancel"

  defp format_prompt_answer_headline(:choose_squad, n, _proj) when is_integer(n),
    do: format_squad_label(n, false)

  defp format_prompt_answer_headline(:choose_squad, :cancel, _proj), do: "Cancel"

  defp format_prompt_answer_headline(:pay_optional_cost, {:auto_pay_optional_x, x, :auto}, _proj)
       when is_integer(x),
       do: "Pay X = #{x}"

  defp format_prompt_answer_headline(
         :pay_optional_cost,
         {:auto_pay_optional_x, x, :all_sources},
         _proj
       )
       when is_integer(x),
       do: "Pay X = #{x} (all sources / side effects)"

  defp format_prompt_answer_headline(
         :pay_optional_cost,
         {:auto_pay_optional_x, x, :lands_only},
         _proj
       )
       when is_integer(x),
       do: "Pay X = #{x} (lands only)"

  defp format_prompt_answer_headline(:pay_optional_cost, {:auto_pay_x, x, :auto}, _proj)
       when is_integer(x),
       do: "Pay X = #{x}"

  defp format_prompt_answer_headline(:pay_optional_cost, {:auto_pay_x, x, pol}, _proj)
       when is_integer(x),
       do: "Pay X = #{x} (#{pol})"

  defp format_prompt_answer_headline(:pay_optional_cost, ans, _proj)
       when ans in [false, :decline],
       do: "Decline payment"

  defp format_prompt_answer_headline(_kind, true, _proj), do: "Yes"
  defp format_prompt_answer_headline(_kind, false, _proj), do: "No"
  defp format_prompt_answer_headline(kind, _ans, _proj), do: format_kind(kind)

  defp color_label(c) when c in [:W, :white], do: "White"
  defp color_label(c) when c in [:U, :blue], do: "Blue"
  defp color_label(c) when c in [:B, :black], do: "Black"
  defp color_label(c) when c in [:R, :red], do: "Red"
  defp color_label(c) when c in [:G, :green], do: "Green"
  defp color_label(other), do: to_string(other)

  defp format_kind(kind) when is_atom(kind),
    do: kind |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  defp default_player_name(:jev), do: "Jev"
  defp default_player_name(:gemini), do: "Gemini Decision"
  defp default_player_name(:local), do: "Local ML"
  defp default_player_name(:heuristic), do: "Heuristic"

  defp card_id(%{object_id: oid}), do: oid
  defp card_id(oid) when is_integer(oid), do: oid

  defp clamp_prob(p) when is_number(p),
    do: p |> max(0.0) |> min(1.0) |> Kernel.*(1.0) |> Float.round(4)

  defp plural(1), do: ""
  defp plural(_), do: "s"
end
