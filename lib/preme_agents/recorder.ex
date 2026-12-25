defmodule PremeAgents.Recorder do
  @moduledoc """
  Synchronously runs a full model-vs-model Magic match on `Preme.Engine` and
  captures every broadcast beat (`projection`, strictly intermediate `frames`,
  `event_log`, `decision` trace, and natural playback `delay_ms`) into a
  self-contained `PremeAgents.Replay` map ready to save as `.json.gz`.

  `mix preme.play` uses this runner for both summary and replay output.
  """

  alias Preme.CardStore
  alias Preme.Determinize
  alias Preme.Engine
  alias Preme.PaymentPlanner
  alias Preme.Playtest.Attempt
  alias Preme.Playtest.Session
  alias Preme.Projection
  alias Preme.Prompt
  alias PremeAgents.BroadcastProjection
  alias PremeAgents.DecisionAttribution
  alias PremeAgents.DecisionClient
  alias PremeAgents.Decks
  alias PremeAgents.Decks.Deck
  alias PremeAgents.Matchup
  alias PremeAgents.ModelContext
  alias PremeAgents.CompiledProvenance
  alias PremeAgents.PaymentBounds
  alias PremeAgents.Replay
  alias PremeAgents.SmartPass

  @seat1 "seat1"
  @seat2 "seat2"
  @default_max_turns 100
  @default_max_steps 3_000
  @max_auto_chain 24
  @recent_events_limit 80

  @delay_decision_ms 1_350
  @delay_spell_cast_ms 1_450
  @delay_resolve_ms 1_250
  @delay_combat_ms 1_500
  @delay_turn_start_ms 1_100
  @delay_quiet_step_ms 500
  @delay_pregame_ms 650

  @doc """
  Records a complete match between `seat1_deck` and `seat2_deck` and returns
  `{:ok, replay}`.

  Options:
    * `:id` — replay slug (defaults to matchup/deck slug + seed)
    * `:matchup_id` — optional classics matchup ID
    * `:category` — `:classic | :preset | :custom`
    * `:title`, `:era`, `:event`, `:story`, `:adaptations`
    * `:seat1_backend`, `:seat2_backend`, `:seat1_model`, `:seat2_model`
    * `:seed` — integer RNG seed (defaults to random)
    * `:max_turns` — turn limit (default 100)
    * `:max_steps` — engine step limit (default 3000)
    * `:card_store`, `:pool` — engine store/pool (required)
    * `:on_progress` — optional `fn event_map -> :ok end` callback for CLI output
  """
  @spec record(Deck.t(), Deck.t(), keyword()) :: {:ok, Replay.t()} | {:error, term()}
  def record(%Deck{} = deck1, %Deck{} = deck2, opts) do
    with {:ok, replay, _diag} <- run(deck1, deck2, opts, true), do: {:ok, replay}
  end

  @doc """
  Records a complete match and returns `{:ok, replay, diagnostics}` where
  `diagnostics` contains PREME `Reproducer` v4 structured `attempts`, `action_log`,
  `findings`, `substitutions`, and `card_store_digest` for private triage and
  zero-API reproduction without bloating the public PREME TV `.json.gz` replay.
  """
  @spec record_with_diagnostics(Deck.t(), Deck.t(), keyword()) ::
          {:ok, Replay.t(), map()} | {:error, term()}
  def record_with_diagnostics(%Deck{} = deck1, %Deck{} = deck2, opts) do
    run(deck1, deck2, opts, true)
  end

  @doc "Run the same game loop, retaining just the result."
  def play(%Deck{} = deck1, %Deck{} = deck2, opts) do
    with {:ok, game, _diag} <- run(deck1, deck2, opts, false), do: {:ok, game.result}
  end

  defp run(deck1, deck2, opts, recording?) do
    start_stamp = if recording?, do: CompiledProvenance.verify!()
    store = Keyword.fetch!(opts, :card_store)
    pool = Keyword.fetch!(opts, :pool)
    spec = Matchup.build(deck1, deck2, opts)

    engine_decks = %{
      @seat1 => Decks.expand_for_engine(spec.seat1.deck, pool),
      @seat2 => Decks.expand_for_engine(spec.seat2.deck, pool)
    }

    engine_spec = %{
      turn_order: [@seat1, @seat2],
      decks: engine_decks,
      seed: spec.seed,
      player_names: %{
        @seat1 => spec.seat1.display_name,
        @seat2 => spec.seat2.display_name
      },
      predefined_tokens: CardStore.predefined_tokens(store)
    }

    with :ok <- check_players(spec, opts),
         {:ok, engine_state} <- start_engine(engine_spec) do
      initial_proj = BroadcastProjection.for_broadcast(engine_state, @seat1, @seat2)
      seats = %{@seat1 => seat_meta(spec.seat1), @seat2 => seat_meta(spec.seat2)}

      runner_state = %{
        card_store: store,
        engine_state: engine_state,
        projection: initial_proj,
        initial_projection: initial_proj,
        seq: 1,
        steps: 0,
        max_turns: Keyword.get(opts, :max_turns, @default_max_turns),
        max_steps: Keyword.get(opts, :max_steps, @default_max_steps),
        smart_pass?: Keyword.get(opts, :smart_pass?, true),
        manland_exclude_oid: Keyword.get(opts, :manland_exclude_oid),
        seats: seats,
        decision_ctxs: %{
          @seat1 =>
            build_decision_ctx(
              spec.seat1,
              spec.seat2,
              store,
              opts,
              Keyword.get(opts, :seat1_client_opts, [])
            ),
          @seat2 =>
            build_decision_ctx(
              spec.seat2,
              spec.seat1,
              store,
              opts,
              Keyword.get(opts, :seat2_client_opts, [])
            )
        },
        recent_events_by_player: %{@seat1 => [], @seat2 => []},
        unseen_plays_by_player: %{@seat1 => 0, @seat2 => 0},
        cancelled_actions: MapSet.new(),
        last_decision_action: nil,
        active_continuation: nil,
        substituted_decision_ids: MapSet.new(),
        next_decision_id: 1,
        session: Session.new(on_attempt: Keyword.get(opts, :on_attempt)),
        attempts_rev: [],
        action_log_rev: [],
        findings_rev: [],
        substitutions: 0,
        recording?: recording?,
        beats_rev: [],
        beat_count: 0,
        decision_count: 0,
        started_at_ms: System.monotonic_time(:millisecond),
        on_progress: Keyword.get(opts, :on_progress),
        decision_override: Keyword.get(opts, :decision_override),
        outcome: nil,
        status: :in_progress,
        ended_reason: nil,
        stopped?: false
      }

      finished = loop(runner_state)
      provenance = if recording?, do: CompiledProvenance.verify!(start_stamp), else: nil
      replay = build_replay(finished, spec, deck1, deck2, opts, provenance)
      diagnostics = build_diagnostics(finished, spec, engine_decks, store, provenance)
      {:ok, Replay.mark_rollbacks(replay, diagnostics.attempts), diagnostics}
    end
  end

  defp check_players(spec, opts) do
    seat_checks = [
      {spec.seat1, Keyword.get(opts, :seat1_client_opts, [])},
      {spec.seat2, Keyword.get(opts, :seat2_client_opts, [])}
    ]

    case Enum.find(seat_checks, fn {seat, seat_opts} ->
           avail_opts = Keyword.merge(Keyword.take(opts, [:http_fun]), seat_opts)
           not DecisionClient.available?(seat.backend, avail_opts)
         end) do
      nil -> :ok
      {seat, _} -> {:error, {:missing_provider_key, seat.backend}}
    end
  end

  defp start_engine(engine_spec) do
    case Engine.new_game(engine_spec) do
      {:ok, gs, _evs} -> {:ok, gs}
      {:awaiting_input, _pid, _prompt, gs, _evs} -> {:ok, gs}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- Main Synchronous Recording Loop ---

  defp loop(%{stopped?: true} = state), do: state

  defp loop(state) do
    proj = state.projection

    cond do
      proj.status == :finished ->
        %{
          state
          | outcome: proj.outcome,
            status: :finished,
            ended_reason: "normal",
            stopped?: true
        }

      proj.turn_number > state.max_turns ->
        %{
          state
          | outcome: :draw,
            status: :turn_limit,
            ended_reason: "turn limit (#{state.max_turns})",
            stopped?: true
        }

      state.steps >= state.max_steps ->
        %{
          state
          | outcome: :draw,
            status: :step_limit,
            ended_reason: "step limit (#{state.max_steps})",
            stopped?: true
        }

      true ->
        state
        |> step_once()
        |> loop()
    end
  end

  defp step_once(state) do
    case active_prompt(state.engine_state, state.projection) do
      {:prompt, pid, seat_proj, prompt} ->
        handle_prompt(state, pid, seat_proj, prompt)

      :none ->
        handle_priority(state)
    end
  end

  defp handle_prompt(state, pid, _seat_proj, %{kind: :pay_mana} = prompt) do
    prev_cont = state.active_continuation
    cont_id = proven_continuation_decision_id(state, pid, prompt)

    case auto_pay_step(state, pid, prompt, [], [], [], cont_id) do
      {:ok, state, frames, logs, events, pay_meta} ->
        state =
          if pay_meta[:cancelled?] == true do
            recovery = pay_mana_cancel_recovery([], pay_meta)

            state
            |> attribute_continuation_recovery(cont_id, recovery.applied_action, recovery)
            |> clear_continuation()
          else
            advance_continuation(state, prev_cont, cont_id, pid, pay_meta[:record])
          end

        commit_beat(state, frames, logs, nil, events)

      {:stalled, state, reason, rejections} ->
        recovery = %{
          path: :terminal_failure,
          reason: reason,
          rejections: rejections,
          applied_action: nil
        }

        state
        |> attribute_continuation_recovery(cont_id, nil, recovery)
        |> clear_continuation()
        |> stop_as_draw(reason)
    end
  end

  defp handle_prompt(state, pid, seat_proj, prompt) do
    seat_ctx = Map.fetch!(state.decision_ctxs, pid)
    exclude_oid = active_manland_exclude_oid(state, pid)

    prep_opts =
      [
        card_store: state.card_store,
        optional_x_sources: Map.get(seat_ctx, :optional_x_sources, :auto),
        smart_pass?: state.smart_pass?
      ] ++ if(is_integer(exclude_oid), do: [manland_exclude_oid: exclude_oid], else: [])

    case PaymentBounds.prepare_prompt(state.engine_state, pid, prompt, prep_opts) do
      %{disposition: :engine_forced, forced_answer: {:ok, :cancel}, prompt: prepared, reason: why} ->
        cancel_unpayable_prompt(state, pid, prepared, why)

      %{disposition: :engine_forced, forced_answer: {:ok, ans}, prompt: prepared} ->
        apply_and_commit_auto(state, pid, prepared, {:respond, prepared.id, ans}, :auto_prompt)

      %{disposition: :strategic_shortcut, forced_answer: {:ok, ans}, prompt: prepared} ->
        apply_and_commit_auto(state, pid, prepared, {:respond, prepared.id, ans}, :auto_prompt)

      %{disposition: :decide, prompt: prepared} ->
        dispatch_model_prompt(state, pid, seat_proj, prepared)
    end
  end

  defp dispatch_model_prompt(state, pid, seat_proj, prompt) do
    case narrow_hybrid_prompt(state, pid, prompt) do
      {:auto, only_alt} -> apply_hybrid_and_drain(state, pid, prompt, only_alt)
      :cancel -> cancel_unpayable_prompt(state, pid, prompt, :no_payable_hybrid)
      narrowed_prompt -> decide_and_apply_prompt(state, pid, seat_proj, narrowed_prompt)
    end
  end

  defp handle_priority(%{projection: %{priority_player_id: pid}} = state) when is_binary(pid) do
    state = clear_continuation(state)
    {legal, unsure_actions} = legal_actions_with_unsure(state, pid)
    seat_proj = Projection.for_player(state.engine_state, pid)

    cond do
      legal == [] ->
        stop_as_draw(state, "no legal actions")

      SmartPass.auto_pass?(seat_proj, pid, legal, state.smart_pass?) ->
        chain_auto_passes(state, pid, [], [], [], 0)

      true ->
        decide_and_apply_priority(state, pid, legal, unsure_actions)
    end
  end

  defp handle_priority(state) do
    state |> clear_continuation() |> stop_as_draw("stalled")
  end

  defp decide_and_apply_prompt(state, pid, seat_proj, prompt) do
    recent = Map.get(state.recent_events_by_player, pid, [])

    ctx =
      state.decision_ctxs
      |> Map.fetch!(pid)
      |> attach_local_determinizer(state.engine_state, pid)
      |> Map.put(:min_recent_plays, Map.get(state.unseen_plays_by_player, pid, 0))

    {answer, trace, next_ctx} =
      DecisionClient.answer_prompt(seat_proj, prompt, recent, ctx)

    {answer, trace} = maybe_override(state.decision_override, :prompt, pid, prompt, answer, trace)

    state =
      state
      |> put_in([:decision_ctxs, pid], clear_local_determinizer(next_ctx))
      |> maybe_mark_recent_plays_seen(pid, trace)

    prev_cont = state.active_continuation
    {state, tagged_trace} = tag_decision(state, trace)
    emit_progress(state, tagged_trace)
    own_decision_id = tagged_trace && tagged_trace[:id]

    {decision_id, inherited_cont?, first_source} =
      case own_decision_id do
        id when is_integer(id) ->
          {id, false, :policy}

        nil ->
          case proven_continuation_decision_id(state, pid, prompt) do
            id when is_integer(id) -> {id, true, :auto_prompt}
            nil -> {nil, false, :auto_prompt}
          end
      end

    prompt_ctx = %{
      prev_cont: prev_cont,
      inherited_cont?: inherited_cont?,
      first_source: first_source
    }

    attempted = {:respond, prompt.id, answer}

    case PaymentBounds.classify_optional_x_answer(prompt, answer) do
      {:attempt, action} ->
        handle_explicit_optional_x(state, pid, prompt, action, tagged_trace, decision_id, true)

      {:respond_fail_closed, action} ->
        handle_explicit_optional_x(state, pid, prompt, action, tagged_trace, decision_id, false)

      {:decline, action} ->
        handle_optional_x_decline(state, pid, prompt, action, tagged_trace, decision_id)

      :standard ->
        # Some optional costs (such as paying life as a land enters) take a
        # direct answer. A failed mana probe would mislabel it as a substitution.
        if prompt.kind == :pay_optional_cost and answer == true and
             Preme.Prompt.PaymentSpec.from_state(state.engine_state, pid, []) !=
               {:error, :no_pending_payment} do
          handle_pay_optional_cost(
            state,
            pid,
            seat_proj,
            prompt,
            tagged_trace,
            decision_id,
            attempted,
            prompt_ctx
          )
        else
          if MapSet.member?(state.cancelled_actions, {:prompt_answer, prompt.id, answer}) do
            fallbacks =
              DecisionClient.fallback_prompt_candidates(seat_proj, prompt, answer)
              |> reject_cancelled_prompt_answers(prompt.id, state.cancelled_actions)

            try_prompt_candidates(
              state,
              pid,
              seat_proj,
              prompt,
              fallbacks,
              tagged_trace,
              decision_id,
              attempted,
              [],
              true,
              prompt_ctx
            )
          else
            try_prompt_candidates(
              state,
              pid,
              seat_proj,
              prompt,
              [{answer, :model}],
              tagged_trace,
              decision_id,
              attempted,
              [],
              false,
              prompt_ctx
            )
          end
        end
    end
  end

  defp handle_explicit_optional_x(
         state,
         pid,
         prompt,
         action,
         trace,
         decision_id,
         include_exclude_oid?
       ) do
    exclude_oid = if include_exclude_oid?, do: active_manland_exclude_oid(state, pid), else: nil

    action_opts =
      [source: :policy, decision_ref: decision_id] ++
        if(is_integer(exclude_oid), do: [manland_exclude_oid: exclude_oid], else: [])

    trace = refresh_optional_x_trace(trace, action, state, pid, prompt, exclude_oid)

    case run_session_action(state, pid, action, action_opts) do
      {:ok, next_state, frame, logs, events, _rec} ->
        final_trace = attach_execution(trace, action, action, nil, nil)
        next_state = clear_continuation(next_state)
        commit_beat(next_state, [frame], logs, final_trace, events)

      {:error, next_state, reason, rec} ->
        rej = %{
          attempt_index: rec.attempt_index,
          attempted: action,
          reason: reason,
          candidate_source: :model
        }

        recovery = %{
          path: :optional_x_payment_rejected,
          reason: reason,
          rejections: [rej],
          applied_action: nil
        }

        final_trace = attach_execution(trace, action, nil, nil, recovery)

        next_state
        |> mark_substitution(decision_id)
        |> clear_continuation()
        |> commit_beat([], [], final_trace, [])
        |> stop_as_draw("optional_x_payment_rejected (#{inspect(action)}): #{inspect(reason)}")

      {:crash, next_state, _reason, _rec} ->
        next_state
        |> clear_continuation()
        |> stop_as_crash("payment_planner_crash on optional_x payment")
    end
  end

  defp handle_optional_x_decline(state, pid, prompt, action, trace, decision_id) do
    exclude_oid = active_manland_exclude_oid(state, pid)
    trace = refresh_optional_x_trace(trace, action, state, pid, prompt, exclude_oid)

    case run_session_action(state, pid, action, source: :policy, decision_ref: decision_id) do
      {:ok, next_state, frame, logs, events, _rec} ->
        final_trace = attach_execution(trace, action, action, nil, nil)
        next_state = clear_continuation(next_state)
        commit_beat(next_state, [frame], logs, final_trace, events)

      {:error, next_state, reason, rec} ->
        rej = %{
          attempt_index: rec.attempt_index,
          attempted: action,
          reason: reason,
          candidate_source: :model
        }

        recovery = %{
          path: :optional_x_payment_rejected,
          reason: reason,
          rejections: [rej],
          applied_action: nil
        }

        final_trace = attach_execution(trace, action, nil, nil, recovery)

        next_state
        |> mark_substitution(decision_id)
        |> clear_continuation()
        |> commit_beat([], [], final_trace, [])
        |> stop_as_draw("optional_x_decline_rejected (#{inspect(action)}): #{inspect(reason)}")

      {:crash, next_state, _reason, _rec} ->
        next_state
        |> clear_continuation()
        |> stop_as_crash("engine_crash declining optional_x prompt")
    end
  end

  defp refresh_optional_x_trace(nil, _action, _state, _pid, _prompt, _exclude_oid), do: nil

  defp refresh_optional_x_trace(trace, action, state, pid, prompt, exclude_oid)
       when is_map(trace) do
    seat_ctx = Map.fetch!(state.decision_ctxs, pid)
    permitted = Map.get(seat_ctx, :optional_x_sources, :auto)
    existing = Map.get(trace, :optional_x_decision) || %{}
    bounds = Map.get(prompt, :payment_bounds)

    meta = %{
      permitted_policy: Map.get(existing, :permitted_policy, permitted),
      manland_exclude_oid:
        if(is_integer(exclude_oid),
          do: exclude_oid,
          else:
            Map.get(existing, :manland_exclude_oid) || (bounds && bounds[:manland_exclude_oid])
        ),
      verified_values: Map.get(existing, :verified_values, []),
      unknown_values: Map.get(existing, :unknown_values, []),
      excluded_values: Map.get(existing, :excluded_values, []),
      out_of_window?: Map.get(existing, :out_of_window?, false)
    }

    trace
    |> Map.put(:optional_x_policy, meta.permitted_policy)
    |> Map.put(:optional_x_decision, DecisionClient.optional_x_decision_summary(action, meta))
  end

  defp handle_pay_optional_cost(
         state,
         pid,
         seat_proj,
         prompt,
         trace,
         decision_id,
         attempted,
         prompt_ctx
       ) do
    case run_session_action(state, pid, :auto_pay_optional,
           source: prompt_ctx.first_source,
           decision_ref: decision_id
         ) do
      {:ok, state, frame, logs, events, _rec} ->
        final_trace = attach_execution(trace, attempted, :auto_pay_optional, nil, nil)
        state = clear_continuation(state)
        commit_beat(state, [frame], logs, final_trace, events)

      {:error, state, reason, rec} ->
        rej = %{attempt_index: rec.attempt_index, attempted: :auto_pay_optional, reason: reason}

        try_prompt_candidates(
          state,
          pid,
          seat_proj,
          prompt,
          [{true, :fallback_true}, {false, :fallback_decline}],
          trace,
          decision_id,
          attempted,
          [rej],
          true,
          prompt_ctx
        )

      {:crash, state, _reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("payment_planner_crash on pay_optional_cost")
    end
  end

  defp reject_cancelled_prompt_answers(candidates, prompt_id, cancelled) do
    Enum.reject(candidates, fn {ans, _src} ->
      MapSet.member?(cancelled, {:prompt_answer, prompt_id, ans})
    end)
  end

  defp try_prompt_candidates(
         state,
         _pid,
         _seat_proj,
         prompt,
         [],
         trace,
         decision_id,
         attempted,
         rejections_rev,
         _fallbacks_loaded?,
         prompt_ctx
       ) do
    rejs = Enum.reverse(rejections_rev)

    first_reason =
      case rejs do
        [%{reason: r} | _] -> r
        _ -> :all_prompt_answers_rejected
      end

    recovery = %{
      path: :terminal_failure,
      reason: first_reason,
      rejections: rejs,
      applied_action: nil
    }

    if prompt_ctx.inherited_cont? do
      state
      |> attribute_continuation_recovery(decision_id, nil, recovery)
      |> clear_continuation()
      |> commit_beat([], [], nil, [])
      |> stop_as_draw("all prompt answers rejected (#{prompt.kind})")
    else
      final_trace = attach_execution(trace, attempted, nil, nil, recovery)

      state
      |> mark_substitution(decision_id)
      |> clear_continuation()
      |> commit_beat([], [], final_trace, [])
      |> stop_as_draw("all prompt answers rejected (#{prompt.kind})")
    end
  end

  defp try_prompt_candidates(
         state,
         pid,
         seat_proj,
         prompt,
         [{ans, cand_source} | rest],
         trace,
         decision_id,
         attempted,
         rejections_rev,
         fallbacks_loaded?,
         prompt_ctx
       ) do
    state =
      if prompt.kind == :choose_cast_from_exile and ans != :done,
        do: %{state | last_decision_action: {:prompt_answer, prompt.id, ans}},
        else: state

    action = {:respond, prompt.id, ans}

    source =
      if rejections_rev == [] and cand_source == :model,
        do: prompt_ctx.first_source,
        else: :fallback

    case run_session_action(state, pid, action, source: source, decision_ref: decision_id) do
      {:ok, state, frame, logs, events, rec} ->
        cancelled_self? = match?({:cancelled, _}, rec.outcome) or ans == :cancel

        state =
          if cancelled_self?,
            do: remember_cancelled(state, state.last_decision_action),
            else: state

        {state, frames, logs, events, pay_meta} =
          drain_immediate_pay_mana(state, pid, [frame], logs, events, decision_id)

        {final_trace, state} =
          if prompt_ctx.inherited_cont? do
            finalize_inherited_prompt_continuation(
              state,
              pid,
              decision_id,
              attempted,
              action,
              cand_source,
              rejections_rev,
              pay_meta,
              rec,
              cancelled_self?,
              prompt_ctx.prev_cont
            )
          else
            {final_trace, state} =
              finalize_prompt_trace(
                state,
                trace,
                decision_id,
                attempted,
                action,
                cand_source,
                rejections_rev,
                pay_meta
              )

            state =
              if cancelled_self? or pay_meta[:cancelled?] == true or pay_meta[:stalled?] == true do
                clear_continuation(state)
              else
                open_continuation(state, decision_id, pid, pay_meta[:record] || rec)
              end

            {final_trace, state}
          end

        commit_beat(state, frames, logs, final_trace, events)

      {:error, state, reason, rec} ->
        rej = %{
          attempt_index: rec.attempt_index,
          attempted: action,
          reason: reason,
          candidate_source: cand_source
        }

        {next_rest, next_loaded?} =
          if rest == [] and not fallbacks_loaded? do
            fallbacks =
              DecisionClient.fallback_prompt_candidates(seat_proj, prompt, ans)
              |> reject_cancelled_prompt_answers(prompt.id, state.cancelled_actions)

            {fallbacks, true}
          else
            {rest, fallbacks_loaded?}
          end

        try_prompt_candidates(
          state,
          pid,
          seat_proj,
          prompt,
          next_rest,
          trace,
          decision_id,
          attempted,
          [rej | rejections_rev],
          next_loaded?,
          prompt_ctx
        )

      {:crash, state, _reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("engine_crash answering prompt (#{prompt.kind})")
    end
  end

  defp finalize_inherited_prompt_continuation(
         state,
         pid,
         decision_id,
         attempted,
         action,
         cand_source,
         rejections_rev,
         pay_meta,
         rec,
         cancelled_self?,
         prev_cont
       ) do
    rejs = Enum.reverse(rejections_rev)

    state =
      cond do
        pay_meta[:cancelled?] == true ->
          recovery = pay_mana_cancel_recovery(rejs, pay_meta)

          state
          |> attribute_continuation_recovery(decision_id, recovery.applied_action, recovery)
          |> clear_continuation()

        pay_meta[:stalled?] == true ->
          recovery = terminal_pay_recovery(rejs, pay_meta)

          state
          |> attribute_continuation_recovery(decision_id, nil, recovery)
          |> clear_continuation()

        cancelled_self? ->
          recovery = %{
            path: :auto_prompt_cancel,
            reason: :unpayable_prompt,
            rejections: rejs,
            applied_action: action
          }

          state
          |> attribute_continuation_recovery(decision_id, action, recovery)
          |> clear_continuation()

        rejs != [] or action != attempted ->
          recovery = prompt_fallback_recovery(attempted, action, cand_source, rejs)

          state
          |> attribute_continuation_recovery(decision_id, action, recovery)
          |> advance_continuation(prev_cont, decision_id, pid, pay_meta[:record] || rec)

        true ->
          advance_continuation(state, prev_cont, decision_id, pid, pay_meta[:record] || rec)
      end

    {nil, state}
  end

  defp finalize_prompt_trace(
         state,
         trace,
         decision_id,
         attempted,
         applied,
         cand_source,
         rejections_rev,
         pay_meta
       ) do
    rejs = Enum.reverse(rejections_rev)

    cond do
      pay_meta[:cancelled?] == true ->
        recovery = pay_mana_cancel_recovery(rejs, pay_meta)

        {attach_execution(trace, attempted, recovery.applied_action, nil, recovery),
         mark_substitution(state, decision_id)}

      pay_meta[:stalled?] == true ->
        recovery = terminal_pay_recovery(rejs, pay_meta)

        {attach_execution(trace, attempted, nil, nil, recovery),
         mark_substitution(state, decision_id)}

      rejs != [] or applied != attempted ->
        recovery = prompt_fallback_recovery(attempted, applied, cand_source, rejs)

        {attach_execution(trace, attempted, applied, nil, recovery),
         mark_substitution(state, decision_id)}

      true ->
        {attach_execution(trace, attempted, applied, nil, nil), state}
    end
  end

  defp pay_mana_cancel_recovery(rejs, pay_meta) do
    %{
      path: :pay_mana_cancel,
      reason: pay_meta[:reason] || :insufficient_mana,
      rejections: rejs ++ (pay_meta[:rejections] || []),
      applied_action: pay_meta[:applied_action] || :cancel
    }
  end

  defp terminal_pay_recovery(rejs, pay_meta) do
    %{
      path: :terminal_failure,
      reason: pay_meta[:reason] || :payment_stalled,
      rejections: rejs ++ (pay_meta[:rejections] || []),
      applied_action: nil
    }
  end

  defp prompt_fallback_recovery(attempted, applied, cand_source, rejs) do
    path =
      if match?({:respond, _, true}, attempted) and
           Enum.any?(rejs, &(&1.attempted == :auto_pay_optional)),
         do: :optional_cost_fallback,
         else: :prompt_fallback

    reason =
      case rejs do
        [%{reason: r} | _] -> r
        _ -> :previously_cancelled
      end

    %{
      path: path,
      reason: reason,
      rejections: rejs,
      applied_action: applied,
      applied_source: cand_source
    }
  end

  defp engine_prompt_cancellable?(%{cancellable?: true}), do: true
  defp engine_prompt_cancellable?(_), do: false

  defp stop_as_draw(state, reason) do
    %{state | outcome: :draw, status: :stalled, ended_reason: reason, stopped?: true}
  end

  defp stop_as_crash(state, reason) do
    %{state | outcome: :draw, status: :crashed, ended_reason: reason, stopped?: true}
  end

  defp decide_and_apply_priority(state, pid, legal, unsure_actions) do
    seat_proj = Projection.for_player(state.engine_state, pid)
    recent = Map.get(state.recent_events_by_player, pid, [])

    ctx =
      state.decision_ctxs
      |> Map.fetch!(pid)
      |> attach_local_determinizer(state.engine_state, pid)
      |> Map.put(:min_recent_plays, Map.get(state.unseen_plays_by_player, pid, 0))

    {action, trace, next_ctx} =
      DecisionClient.choose_action(seat_proj, legal, recent, ctx)

    {action, trace} =
      maybe_override(state.decision_override, :priority, pid, legal, action, trace)

    state =
      state
      |> put_in([:decision_ctxs, pid], clear_local_determinizer(next_ctx))
      |> maybe_mark_recent_plays_seen(pid, trace)
      |> Map.put(:last_decision_action, action)

    {state, tagged_trace} = tag_decision(state, trace)
    emit_progress(state, tagged_trace)
    decision_id = tagged_trace && tagged_trace[:id]
    confirmed? = Attempt.confirmed?(action, legal, %{unsure_actions: unsure_actions})

    case run_session_action(state, pid, action,
           source: :policy,
           decision_ref: decision_id,
           confirmed_legal?: confirmed?
         ) do
      {:ok, state, frame, logs, events, rec} ->
        state =
          if confirmed? and match?({:cancelled, _}, rec.outcome) do
            add_finding(
              state,
              :confirmed_legal_action_cancelled,
              "LegalActions confirmed #{inspect(action)} (not unsure) but Engine returned ActionCancelled",
              %{player: pid, action: action, attempt_index: rec.attempt_index}
            )
          else
            state
          end

        {state, frames, logs, events, pay_meta} =
          drain_immediate_pay_mana(state, pid, [frame], logs, events, decision_id)

        {final_trace, state} =
          cond do
            pay_meta[:cancelled?] == true ->
              recovery = pay_mana_cancel_recovery([], pay_meta)

              {attach_execution(
                 tagged_trace,
                 action,
                 recovery.applied_action,
                 confirmed?,
                 recovery
               ), state |> mark_substitution(decision_id) |> clear_continuation()}

            pay_meta[:stalled?] == true ->
              recovery = terminal_pay_recovery([], pay_meta)

              {attach_execution(tagged_trace, action, nil, confirmed?, recovery),
               state |> mark_substitution(decision_id) |> clear_continuation()}

            match?({:cancelled, _}, rec.outcome) ->
              {attach_execution(tagged_trace, action, action, confirmed?, nil),
               clear_continuation(state)}

            true ->
              {attach_execution(tagged_trace, action, action, confirmed?, nil),
               open_continuation(state, decision_id, pid, pay_meta[:record] || rec)}
          end

        commit_beat(state, frames, logs, final_trace, events)

      {:error, state, reason, rec} ->
        state =
          if confirmed? do
            add_finding(
              state,
              :confirmed_legal_action_rejected,
              "LegalActions confirmed #{inspect(action)} (not unsure) but Engine returned {:error, #{inspect(reason)}}",
              %{player: pid, action: action, reason: reason, attempt_index: rec.attempt_index}
            )
          else
            state
          end

        rej = %{attempt_index: rec.attempt_index, attempted: action, reason: reason}
        apply_fallback_pass(state, pid, tagged_trace, decision_id, action, confirmed?, rej)

      {:crash, state, _reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("engine_crash on priority action #{inspect(action)}")
    end
  end

  defp apply_fallback_pass(state, pid, trace, decision_id, attempted, confirmed?, rej) do
    case run_session_action(state, pid, :pass_priority,
           source: :fallback,
           decision_ref: decision_id,
           recovery_of: rej.attempt_index
         ) do
      {:ok, state, frame, logs, events, _rec} ->
        recovery = %{
          path: :priority_pass_fallback,
          reason: rej.reason,
          rejections: [rej],
          applied_action: :pass_priority
        }

        final_trace = attach_execution(trace, attempted, :pass_priority, confirmed?, recovery)
        state = state |> mark_substitution(decision_id) |> clear_continuation()
        commit_beat(state, [frame], logs, final_trace, events)

      {:error, state, reason, _rec} ->
        recovery = %{
          path: :terminal_failure,
          reason: reason,
          rejections: [rej],
          applied_action: nil
        }

        final_trace = attach_execution(trace, attempted, nil, confirmed?, recovery)

        state
        |> mark_substitution(decision_id)
        |> clear_continuation()
        |> commit_beat([], [], final_trace, [])
        |> stop_as_draw("action error: #{inspect(reason)}")

      {:crash, state, _reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("engine_crash on fallback :pass_priority")
    end
  end

  defp apply_and_commit_auto(state, pid, prompt, action, source) do
    prev_cont = state.active_continuation
    cont_id = proven_continuation_decision_id(state, pid, prompt)

    case run_session_action(state, pid, action, [source: source] ++ decision_ref_opt(cont_id)) do
      {:ok, state, frame, logs, events, rec} ->
        state =
          if match?({:cancelled, _}, rec.outcome) do
            recovery = %{
              path: :auto_prompt_cancel,
              reason: :unpayable_prompt,
              rejections: [],
              applied_action: action
            }

            state
            |> remember_cancelled(state.last_decision_action)
            |> attribute_continuation_recovery(cont_id, action, recovery)
            |> clear_continuation()
          else
            advance_continuation(state, prev_cont, cont_id, pid, rec)
          end

        commit_beat(state, [frame], logs, nil, events)

      {:error, state, reason, rec} ->
        rej = %{attempt_index: rec.attempt_index, attempted: action, reason: reason}

        recovery = %{
          path: :terminal_failure,
          reason: reason,
          rejections: [rej],
          applied_action: nil
        }

        state
        |> attribute_continuation_recovery(cont_id, nil, recovery)
        |> clear_continuation()
        |> stop_as_draw("auto error: #{inspect(reason)}")

      {:crash, state, reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("auto crash: #{inspect(reason)}")
    end
  end

  defp chain_auto_passes(state, pid, frames_acc, logs_acc, events_acc, count) do
    case run_session_action(state, pid, :pass_priority,
           source: :auto_pass,
           confirmed_legal?: true
         ) do
      {:ok, state, frame, logs, events, _rec} ->
        all_frames = frames_acc ++ [frame]
        all_logs = logs_acc ++ logs
        all_events = events_acc ++ events

        if stop_auto_chain?(state, events, count) do
          commit_beat(state, all_frames, all_logs, nil, all_events)
        else
          continue_auto_chain(state, all_frames, all_logs, all_events, count + 1)
        end

      {:error, state, reason, _rec} ->
        state
        |> commit_beat(frames_acc, logs_acc, nil, events_acc)
        |> stop_as_draw("auto-pass failed: #{inspect(reason)}")

      {:crash, state, reason, _rec} ->
        state
        |> commit_beat(frames_acc, logs_acc, nil, events_acc)
        |> stop_as_crash("auto-pass crash: #{inspect(reason)}")
    end
  end

  defp continue_auto_chain(state, frames, logs, events, count) do
    case active_prompt(state.engine_state, state.projection) do
      {:prompt, pid, _seat_proj, prompt} ->
        continue_auto_prompt(state, pid, prompt, frames, logs, events)

      :none ->
        next_pid = state.projection.priority_player_id

        if is_binary(next_pid) and can_auto_pass_seat?(state, next_pid) do
          chain_auto_passes(state, next_pid, frames, logs, events, count)
        else
          commit_beat(state, frames, logs, nil, events)
        end
    end
  end

  defp continue_auto_prompt(state, pid, prompt, frames, logs, events) do
    if prompt.kind in [:declare_attackers, :declare_blockers, :opening_hand] do
      case SmartPass.forced_prompt_answer(prompt) do
        {:ok, ans} ->
          submit_auto_burst(state, pid, {:respond, prompt.id, ans}, frames, logs, events)

        :none ->
          commit_beat(state, frames, logs, nil, events)
      end
    else
      commit_beat(state, frames, logs, nil, events)
    end
  end

  defp submit_auto_burst(state, pid, action, frames_acc, logs_acc, events_acc) do
    case run_session_action(state, pid, action, source: :auto_prompt) do
      {:ok, state, frame, logs, events, _rec} ->
        commit_beat(state, frames_acc ++ [frame], logs_acc ++ logs, nil, events_acc ++ events)

      {:error, state, reason, _rec} ->
        state
        |> commit_beat(frames_acc, logs_acc, nil, events_acc)
        |> stop_as_draw("auto-pass failed: #{inspect(reason)}")

      {:crash, state, reason, _rec} ->
        state
        |> commit_beat(frames_acc, logs_acc, nil, events_acc)
        |> stop_as_crash("auto-prompt crash: #{inspect(reason)}")
    end
  end

  defp drain_immediate_pay_mana(state, pid, frames, logs, events, decision_id) do
    case active_prompt(state.engine_state, state.projection) do
      {:prompt, ^pid, _seat_proj, %{kind: :pay_mana} = prompt} ->
        case auto_pay_step(state, pid, prompt, frames, logs, events, decision_id) do
          {:ok, next_state, next_frames, next_logs, next_events, pay_meta} ->
            {next_state, next_frames, next_logs, next_events, pay_meta}

          {:stalled, next_state, reason, rejections} ->
            {stop_as_draw(next_state, reason), frames, logs, events,
             %{stalled?: true, reason: reason, rejections: rejections}}
        end

      _ ->
        {state, frames, logs, events, %{}}
    end
  end

  defp auto_pay_step(state, pid, prompt, frames, logs, events, decision_id) do
    exclude_oid = active_manland_exclude_oid(state, pid)

    pay_opts =
      [source: :auto_pay, decision_ref: decision_id] ++
        if(is_integer(exclude_oid), do: [manland_exclude_oid: exclude_oid], else: [])

    case run_session_action(state, pid, :auto_pay_mana, pay_opts) do
      {:ok, state, frame, step_logs, step_events, rec} ->
        {:ok, state, frames ++ [frame], logs ++ step_logs, events ++ step_events, %{record: rec}}

      {:error, state, r1, rec1} ->
        rej1 = %{attempt_index: rec1.attempt_index, attempted: :auto_pay_mana, reason: r1}

        case run_session_action(state, pid, :auto_pay_all_sources,
               source: :auto_pay,
               decision_ref: decision_id
             ) do
          {:ok, state, frame, step_logs, step_events, rec} ->
            {:ok, state, frames ++ [frame], logs ++ step_logs, events ++ step_events,
             %{record: rec}}

          {:error, state, r2, rec2} ->
            rej2 = %{
              attempt_index: rec2.attempt_index,
              attempted: :auto_pay_all_sources,
              reason: r2
            }

            maybe_cancel_unpayable_prompt(
              state,
              pid,
              prompt,
              frames,
              logs,
              events,
              decision_id,
              [rej1, rej2]
            )

          {:crash, state, reason, _rec} ->
            {:stalled, stop_as_crash(state, "payment_planner_crash: #{inspect(reason)}"),
             "payment_planner_crash", [rej1]}
        end

      {:crash, state, reason, _rec} ->
        {:stalled, stop_as_crash(state, "payment_planner_crash: #{inspect(reason)}"),
         "payment_planner_crash", []}
    end
  end

  defp active_manland_exclude_oid(%{manland_exclude_oid: oid}, _pid) when is_integer(oid), do: oid
  defp active_manland_exclude_oid(state, pid), do: manland_self_animation_oid(state, pid)

  defp manland_self_animation_oid(
         %{
           last_decision_action: {:activate_ability, oid, _ab_id},
           engine_state: engine_state
         },
         pid
       )
       when is_integer(oid) do
    seat_proj = Projection.for_player(engine_state, pid)

    case Enum.find(Map.get(seat_proj, :battlefield, []), &(&1.object_id == oid)) do
      %{types: types} -> if(:land in types, do: oid, else: nil)
      _ -> nil
    end
  end

  defp manland_self_animation_oid(_state, _pid), do: nil

  defp maybe_cancel_unpayable_prompt(
         state,
         pid,
         prompt,
         frames,
         logs,
         events,
         decision_id,
         pay_rejections
       ) do
    engine_prompt = Map.get(state.engine_state, :pending_prompt)
    cancellable? = match?(%Prompt{}, engine_prompt) and Prompt.cancellable?(engine_prompt)

    if cancellable? do
      cancel_pay_mana_prompt(
        state,
        pid,
        prompt.id,
        frames,
        logs,
        events,
        decision_id,
        pay_rejections
      )
    else
      {:stalled, state, "unpayable non-cancellable mana prompt", pay_rejections}
    end
  end

  defp cancel_pay_mana_prompt(
         state,
         pid,
         prompt_id,
         frames,
         logs,
         events,
         decision_id,
         pay_rejections
       ) do
    cancelled_action = state.last_decision_action
    cancel_action = {:respond, prompt_id, :cancel}

    case run_session_action(state, pid, cancel_action,
           source: :auto_cancel,
           decision_ref: decision_id
         ) do
      {:ok, next_state, frame, step_logs, step_events, _rec} ->
        next_state = remember_cancelled(next_state, cancelled_action)

        pay_meta = %{
          cancelled?: true,
          reason:
            case pay_rejections do
              [%{reason: r} | _] -> r
              _ -> :insufficient_mana
            end,
          rejections: pay_rejections,
          applied_action: cancel_action
        }

        {:ok, next_state, frames ++ [frame], logs ++ step_logs, events ++ step_events, pay_meta}

      {:error, state, reason, rec} ->
        rej = %{attempt_index: rec.attempt_index, attempted: cancel_action, reason: reason}

        {:stalled, state, "cancel pay_mana failed: #{inspect(reason)}", pay_rejections ++ [rej]}

      {:crash, state, reason, _rec} ->
        {:stalled, stop_as_crash(state, "cancel pay_mana crash: #{inspect(reason)}"),
         "cancel pay_mana crash", pay_rejections}
    end
  end

  defp remember_cancelled(state, nil), do: state

  defp remember_cancelled(state, action) do
    %{state | cancelled_actions: MapSet.put(state.cancelled_actions, action)}
  end

  defp try_auto_pay(engine_state, pid) do
    case PaymentPlanner.auto_pay(engine_state, pid, sources: :auto) do
      {:ok, ns, evs} ->
        {:ok, ns, evs}

      {:awaiting_input, _np, _npr, ns, evs} ->
        {:ok, ns, evs}

      {:error, _} ->
        case PaymentPlanner.auto_pay(engine_state, pid, sources: :all_sources) do
          {:ok, ns, evs} -> {:ok, ns, evs}
          {:awaiting_input, _np, _npr, ns, evs} -> {:ok, ns, evs}
          _ -> :error
        end
    end
  rescue
    _ -> :error
  end

  defp run_session_action(state, pid, action, extra_opts) do
    opts = Keyword.merge([card_store: state.card_store], extra_opts)

    {result, rec, next_session} =
      Session.run(state.session, state.engine_state, pid, action, opts)

    state = %{state | session: next_session, attempts_rev: [rec | state.attempts_rev]}

    case result do
      {:ok, next_gs, raw_events} ->
        state = %{state | action_log_rev: [{pid, action} | state.action_log_rev]}
        {s, f, l, e} = commit_transition(state, next_gs, raw_events)
        {:ok, s, f, l, e, rec}

      {:error, reason} ->
        {:error, state, reason, rec}

      {:crash, ex, stack} ->
        kind = Attempt.crash_kind(action)

        state =
          add_finding(
            state,
            kind,
            "Crash on #{inspect(action)}: #{Exception.message(ex)}",
            %{
              player: pid,
              action: action,
              attempt_index: rec.attempt_index,
              exception: inspect(ex.__struct__),
              stack: Exception.format_stacktrace(Enum.take(stack, 10))
            }
          )

        {:crash, state, {kind, ex}, rec}
    end
  end

  defp attach_execution(nil, _attempted, _applied, _confirmed?, _recovery), do: nil

  defp attach_execution(trace, attempted, applied, confirmed?, recovery) when is_map(trace) do
    base =
      trace
      |> Map.put(:attempted_action, attempted)
      |> Map.put(:applied_action, applied)
      |> Map.put(:substituted?, recovery != nil)
      |> Map.put(:recovery, recovery)

    if is_boolean(confirmed?), do: Map.put(base, :confirmed_legal?, confirmed?), else: base
  end

  defp maybe_override(fun, kind, pid, ctx, proposed, trace) when is_function(fun, 4) do
    applied = fun.(kind, pid, ctx, proposed)

    trace =
      if trace && applied !== proposed,
        do: Map.put(trace, :policy_proposal, proposed),
        else: trace

    {applied, trace}
  end

  defp maybe_override(_, _, _, _, proposed, trace), do: {proposed, trace}

  defp add_finding(state, kind, detail, meta) do
    f = %{
      kind: kind,
      step: state.steps,
      turn: Map.get(state.projection, :turn_number, 0),
      detail: detail,
      meta: meta
    }

    %{state | findings_rev: [f | state.findings_rev]}
  end

  defp commit_transition(state, next_gs, raw_events) do
    before_gs = state.engine_state
    next_seq = state.seq + 1
    next_proj = BroadcastProjection.for_broadcast(next_gs, @seat1, @seat2)
    event_filter = Projection.event_filter(raw_events, before_gs, next_gs)
    p1_evs = event_filter.(@seat1)
    p2_evs = event_filter.(@seat2)
    filtered = BroadcastProjection.merge_filtered_events(p1_evs, p2_evs)

    step_logs =
      filtered
      |> Enum.with_index()
      |> Enum.map(fn {ev, idx} -> %{seq: next_seq, index: idx, event: ev} end)

    frame = %{
      seq: next_seq,
      projection: next_proj,
      event_log: step_logs
    }

    unseen_by_player = %{
      @seat1 =>
        Map.get(state.unseen_plays_by_player, @seat1, 0) +
          ModelContext.count_recent_plays(p1_evs),
      @seat2 =>
        Map.get(state.unseen_plays_by_player, @seat2, 0) +
          ModelContext.count_recent_plays(p2_evs)
    }

    recent_by_player = %{
      @seat1 =>
        ModelContext.append_recent_events(
          Map.get(state.recent_events_by_player, @seat1, []),
          p1_evs,
          @recent_events_limit
        ),
      @seat2 =>
        ModelContext.append_recent_events(
          Map.get(state.recent_events_by_player, @seat2, []),
          p2_evs,
          @recent_events_limit
        )
    }

    decision_ctxs = %{
      @seat1 => DecisionClient.update_known_opp_hand(state.decision_ctxs[@seat1], p1_evs, @seat1),
      @seat2 => DecisionClient.update_known_opp_hand(state.decision_ctxs[@seat2], p2_evs, @seat2)
    }

    cancelled =
      if next_proj.step != state.projection.step or
           next_proj.phase != state.projection.phase or
           next_proj.turn_number != state.projection.turn_number or
           (is_binary(state.projection.priority_player_id) and
              is_binary(next_proj.priority_player_id) and
              next_proj.priority_player_id != state.projection.priority_player_id) do
        MapSet.new()
      else
        state.cancelled_actions
      end

    next_state = %{
      state
      | engine_state: next_gs,
        projection: next_proj,
        seq: next_seq,
        steps: state.steps + 1,
        decision_ctxs: decision_ctxs,
        recent_events_by_player: recent_by_player,
        unseen_plays_by_player: unseen_by_player,
        cancelled_actions: cancelled
    }

    {next_state, frame, step_logs, filtered}
  end

  defp commit_beat(state, frames, logs, trace, events) do
    state = %{
      state
      | beat_count: state.beat_count + 1,
        decision_count: state.decision_count + if(is_nil(trace), do: 0, else: 1)
    }

    if state.recording?, do: save_beat(state, frames, logs, trace, events), else: state
  end

  defp save_beat(state, frames, logs, trace, events) do
    intermediate_frames = Enum.reject(frames, &(&1.seq == state.seq))
    beat_index = state.beat_count
    delay_ms = delay_for_beat(events, state.projection, trace)

    beat = %{
      index: beat_index,
      seq: state.seq,
      turn: Map.get(state.projection, :turn_number, 0),
      phase: Map.get(state.projection, :phase),
      step: Map.get(state.projection, :step),
      delay_ms: delay_ms,
      projection: state.projection,
      frames: intermediate_frames,
      event_log: logs,
      decision: trace
    }

    %{state | beats_rev: [beat | state.beats_rev]}
  end

  # --- Helpers & Replay Assembly ---

  defp build_replay(state, spec, deck1, deck2, opts, provenance) do
    beats = Enum.reverse(state.beats_rev)
    duration_s = max(div(System.monotonic_time(:millisecond) - state.started_at_ms, 1_000), 1)

    {outcome_str, winner_pid, winner_name, loser_pid, loser_name} =
      resolve_outcome(state.outcome, state.seats)

    seat_stats = %{
      @seat1 => Map.get(state.decision_ctxs[@seat1], :stats, %{}),
      @seat2 => Map.get(state.decision_ctxs[@seat2], :stats, %{})
    }

    id = Keyword.get_lazy(opts, :id, fn -> default_replay_id(deck1, deck2, spec.seed, opts) end)

    %{
      schema_version: Replay.schema_version(),
      id: id,
      matchup_id: Keyword.get(opts, :matchup_id),
      category: Keyword.get(opts, :category, infer_category(deck1, deck2)),
      title: Keyword.get(opts, :title, "#{deck1.name} vs. #{deck2.name}"),
      era: Keyword.get(opts, :era, deck1.era || deck2.era),
      event: Keyword.get(opts, :event, deck1.event || deck2.event),
      story: Keyword.get(opts, :story),
      adaptations: Keyword.get(opts, :adaptations, collect_adaptations(deck1, deck2)),
      decision_options:
        Map.new(state.decision_ctxs, fn {pid, ctx} ->
          {pid, Map.take(ctx, DecisionClient.recorded_option_keys())}
        end),
      unrecorded_options: collect_unrecorded_options(opts),
      recorded_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      provenance: provenance,
      mode: spec.mode,
      seed: spec.seed,
      seats: state.seats,
      result: %{
        outcome: outcome_str,
        winner_player_id: winner_pid,
        winner_display_name: winner_name,
        loser_player_id: loser_pid,
        loser_display_name: loser_name,
        ended_reason: state.ended_reason,
        turn_count: Map.get(state.projection, :turn_number, 0),
        beat_count: state.beat_count,
        decision_count: state.decision_count,
        substitutions: state.substitutions,
        findings_count: length(state.findings_rev),
        scripted?: is_function(state.decision_override, 4),
        duration_seconds: duration_s,
        seat_stats: seat_stats
      },
      initial_projection: state.initial_projection,
      beats: beats
    }
  end

  defp seat_meta(seat_spec) do
    %{
      player_id: seat_spec.player_id,
      backend: seat_spec.backend,
      model: seat_spec.model,
      display_name: seat_spec.display_name,
      deck_id: seat_spec.deck.id,
      deck_name: seat_spec.deck.name,
      deck_by: seat_spec.deck.by,
      deck_era: seat_spec.deck.era,
      deck_cards: Enum.map(seat_spec.deck.cards, &%{card: &1.card, count: &1.count})
    }
  end

  defp build_diagnostics(state, spec, engine_decks, store, provenance) do
    %{
      seed: spec.seed,
      provenance: provenance,
      turn_order: [@seat1, @seat2],
      decks: engine_decks,
      status: state.status,
      outcome: state.outcome,
      turns: Map.get(state.projection, :turn_number, 0),
      steps: state.steps,
      action_log: Enum.reverse(state.action_log_rev),
      attempts: Enum.reverse(state.attempts_rev),
      findings: Enum.reverse(state.findings_rev),
      audit_flags: [],
      transcript: [],
      substitutions: state.substitutions,
      card_store_digest: CardStore.snapshot_digest(store)
    }
  end

  defp attach_local_determinizer(%{backend: :local} = ctx, engine_state, viewer_id) do
    Map.put(ctx, :determinize_fn, fn det_seed ->
      case Determinize.sample(engine_state, viewer_id, det_seed) do
        {:ok, sampled} -> sampled
        {:error, _} -> nil
      end
    end)
  end

  defp attach_local_determinizer(ctx, _engine_state, _viewer_id), do: ctx

  defp clear_local_determinizer(ctx) do
    ctx
    |> Map.put(:determinize_fn, nil)
    |> Map.delete(:current_proj)
    |> Map.delete(:current_kind)
    |> Map.delete(:current_items)
    |> Map.delete(:min_recent_plays)
  end

  defp maybe_mark_recent_plays_seen(state, pid, %{prompt_requests: [_ | _]}) do
    put_in(state.unseen_plays_by_player[pid], 0)
  end

  defp maybe_mark_recent_plays_seen(state, _pid, _trace), do: state

  defp build_decision_ctx(seat_spec, opp_spec, store, opts, extra_client_opts) do
    pacers = Keyword.get(opts, :pacers, %{})
    pacer_pid = Map.get(pacers, seat_spec.backend) || Keyword.get(opts, :pacer_pid)

    base_opts = [
      backend: seat_spec.backend,
      model: seat_spec.model,
      player_name: seat_spec.display_name,
      deck_name: seat_spec.deck.name,
      deck_cards: seat_spec.deck.cards,
      deck_card_names: Enum.map(seat_spec.deck.cards, & &1.card),
      deck_strategy: ModelContext.deck_strategy(seat_spec.deck),
      opponent_deck_name: opp_spec.deck.name,
      opponent_deck_cards: opp_spec.deck.cards,
      opponent_deck_strategy: ModelContext.deck_strategy(opp_spec.deck),
      card_store: store,
      temperature: Keyword.get(opts, :temperature, 0.0),
      debias_margin: Keyword.get(opts, :debias_margin, 0.0),
      combat_math?: Keyword.get(opts, :combat_math?, true),
      anti_vote_split?: Keyword.get(opts, :anti_vote_split?, true),
      optional_x_sources: Keyword.get(opts, :optional_x_sources, :auto),
      pacer_pid: pacer_pid,
      http_fun: Keyword.get(opts, :http_fun)
    ]

    DecisionClient.new_ctx(Keyword.merge(base_opts, extra_client_opts))
  end

  defp collect_unrecorded_options(opts) do
    unrecorded_keys = DecisionClient.unrecorded_option_keys()

    seat_opts =
      for {seat, key} <- [{"seat1", :seat1_client_opts}, {"seat2", :seat2_client_opts}],
          option <- Keyword.keys(Keyword.get(opts, key, [])),
          option in unrecorded_keys,
          do: {seat, option}

    recorder_opts =
      if Keyword.get(opts, :smart_pass?, true) == false,
        do: [{"recorder", :smart_pass?}],
        else: []

    seat_opts ++ recorder_opts
  end

  defp narrow_hybrid_prompt(
         state,
         pid,
         %{kind: :choose_hybrid, options: %{alternatives: alts}} = prompt
       )
       when is_list(alts) and length(alts) > 1 do
    case Enum.filter(alts, &hybrid_alt_payable?(state, pid, prompt.id, &1)) do
      [only] -> {:auto, only}
      [_ | _] = payable -> put_in(prompt, [:options, :alternatives], payable)
      [] -> if(engine_prompt_cancellable?(prompt), do: :cancel, else: prompt)
    end
  end

  defp narrow_hybrid_prompt(_state, _pid, prompt), do: prompt

  defp cancel_unpayable_prompt(state, pid, prompt, cancel_reason) do
    cancelled_action = state.last_decision_action
    cont_id = proven_continuation_decision_id(state, pid, prompt)
    cancel_action = {:respond, prompt.id, :cancel}

    case run_session_action(
           state,
           pid,
           cancel_action,
           [source: :auto_cancel] ++ decision_ref_opt(cont_id)
         ) do
      {:ok, next_state, frame, logs, events, _rec} ->
        recovery = %{
          path: :auto_prompt_cancel,
          reason: cancel_reason,
          rejections: [],
          applied_action: cancel_action
        }

        next_state =
          next_state
          |> remember_cancelled(cancelled_action)
          |> attribute_continuation_recovery(cont_id, cancel_action, recovery)
          |> clear_continuation()

        commit_beat(next_state, [frame], logs, nil, events)

      {:error, state, reason, rec} ->
        rej = %{attempt_index: rec.attempt_index, attempted: cancel_action, reason: reason}

        recovery = %{
          path: :terminal_failure,
          reason: reason,
          rejections: [rej],
          applied_action: nil
        }

        state
        |> attribute_continuation_recovery(cont_id, nil, recovery)
        |> clear_continuation()
        |> stop_as_draw("cancel #{prompt.kind} error: #{inspect(reason)}")

      {:crash, state, reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("cancel #{prompt.kind} crash: #{inspect(reason)}")
    end
  end

  defp legal_actions_for_seat(state, pid) do
    {legal, _unsure} = legal_actions_with_unsure(state, pid)
    legal
  end

  defp legal_actions_with_unsure(state, pid) do
    {legal, stats} = Engine.legal_actions_with_stats(state.engine_state, pid)
    filtered = Enum.reject(legal, &MapSet.member?(state.cancelled_actions, &1))
    {filtered, stats.unsure_actions}
  end

  defp hybrid_alt_payable?(state, pid, prompt_id, alt) do
    case Engine.handle_action(state.engine_state, pid, {:respond, prompt_id, alt},
           card_store: state.card_store
         ) do
      {:ok, _, _} ->
        true

      {:awaiting_input, ^pid, %{kind: :pay_mana}, next_gs, _} ->
        match?({:ok, _, _}, try_auto_pay(next_gs, pid))

      {:awaiting_input, _, _, _, _} ->
        true

      {:error, _} ->
        false
    end
  rescue
    _ -> false
  end

  defp apply_hybrid_and_drain(state, pid, prompt, alt) do
    prev_cont = state.active_continuation
    cont_id = proven_continuation_decision_id(state, pid, prompt)
    action = {:respond, prompt.id, alt}

    case run_session_action(
           state,
           pid,
           action,
           [source: :auto_prompt] ++ decision_ref_opt(cont_id)
         ) do
      {:ok, state, frame, logs, events, rec} ->
        {state, frames, logs, events, pay_meta} =
          drain_immediate_pay_mana(state, pid, [frame], logs, events, cont_id)

        state =
          cond do
            pay_meta[:cancelled?] == true ->
              recovery = pay_mana_cancel_recovery([], pay_meta)

              state
              |> attribute_continuation_recovery(cont_id, recovery.applied_action, recovery)
              |> clear_continuation()

            pay_meta[:stalled?] == true ->
              recovery = terminal_pay_recovery([], pay_meta)

              state
              |> attribute_continuation_recovery(cont_id, nil, recovery)
              |> clear_continuation()

            true ->
              advance_continuation(state, prev_cont, cont_id, pid, pay_meta[:record] || rec)
          end

        commit_beat(state, frames, logs, nil, events)

      {:error, state, reason, rec} ->
        rej = %{attempt_index: rec.attempt_index, attempted: action, reason: reason}

        recovery = %{
          path: :terminal_failure,
          reason: reason,
          rejections: [rej],
          applied_action: nil
        }

        state
        |> attribute_continuation_recovery(cont_id, nil, recovery)
        |> clear_continuation()
        |> stop_as_draw("auto hybrid error: #{inspect(reason)}")

      {:crash, state, reason, _rec} ->
        state
        |> clear_continuation()
        |> stop_as_crash("auto hybrid crash: #{inspect(reason)}")
    end
  end

  defp proven_continuation_decision_id(state, pid, prompt) do
    DecisionAttribution.resolve(
      state.active_continuation,
      state.engine_state,
      state.session,
      pid,
      prompt
    )
  end

  defp open_continuation(state, decision_id, pid, rec) do
    %{
      state
      | active_continuation:
          DecisionAttribution.open(decision_id, pid, state.engine_state, state.session, rec)
    }
  end

  defp advance_continuation(state, prev_cont, cont_id, pid, rec) do
    %{
      state
      | active_continuation:
          DecisionAttribution.advance(
            prev_cont,
            cont_id,
            pid,
            state.engine_state,
            state.session,
            rec
          )
    }
  end

  defp clear_continuation(state), do: %{state | active_continuation: nil}

  defp decision_ref_opt(id) when is_integer(id), do: [decision_ref: id]
  defp decision_ref_opt(_), do: []

  defp mark_substitution(state, decision_id) when is_integer(decision_id) do
    if MapSet.member?(state.substituted_decision_ids, decision_id) do
      state
    else
      %{
        state
        | substitutions: state.substitutions + 1,
          substituted_decision_ids: MapSet.put(state.substituted_decision_ids, decision_id)
      }
    end
  end

  defp mark_substitution(state, _decision_id) do
    %{state | substitutions: state.substitutions + 1}
  end

  defp attribute_continuation_recovery(state, nil, _applied_action, _recovery), do: state

  defp attribute_continuation_recovery(state, decision_id, applied_action, recovery)
       when is_integer(decision_id) and is_map(recovery) do
    state = mark_substitution(state, decision_id)

    if state.recording? do
      beats_rev =
        Enum.map(state.beats_rev, fn
          %{decision: %{id: ^decision_id} = trace} = beat ->
            merged_recovery = merge_continuation_recovery(trace[:recovery], recovery)

            updated_trace =
              trace
              |> Map.put(:applied_action, applied_action)
              |> Map.put(:substituted?, true)
              |> Map.put(:recovery, merged_recovery)

            %{beat | decision: updated_trace}

          beat ->
            beat
        end)

      %{state | beats_rev: beats_rev}
    else
      state
    end
  end

  defp merge_continuation_recovery(nil, recovery), do: recovery

  defp merge_continuation_recovery(existing, recovery)
       when is_map(existing) and is_map(recovery) do
    prior_rejs = Map.get(existing, :rejections, [])
    new_rejs = Map.get(recovery, :rejections, [])
    Map.put(recovery, :rejections, prior_rejs ++ new_rejs)
  end

  defp tag_decision(state, nil), do: {state, nil}

  defp tag_decision(state, trace) when is_map(trace) do
    id = state.next_decision_id
    tagged = Map.put(trace, :id, id)
    {%{state | next_decision_id: id + 1}, tagged}
  end

  defp emit_progress(%{on_progress: fun} = state, trace)
       when is_function(fun, 1) and is_map(trace) do
    fun.(%{turn: Map.get(state.projection, :turn_number, 0), trace: trace})
  end

  defp emit_progress(_, _), do: :ok

  defp active_prompt(engine_state, proj) do
    case proj.pending_prompt do
      %{waiting_for: pid} when is_binary(pid) ->
        seat_proj = Projection.for_player(engine_state, pid)

        case Projection.describe_prompt(engine_state, pid) || seat_proj.pending_prompt do
          %{id: _} = prompt ->
            {:prompt, pid, seat_proj, prompt}

          _ ->
            :none
        end

      _ ->
        :none
    end
  end

  defp can_auto_pass_seat?(state, pid) do
    legal = legal_actions_for_seat(state, pid)
    seat_proj = Projection.for_player(state.engine_state, pid)
    SmartPass.auto_pass?(seat_proj, pid, legal, state.smart_pass?)
  end

  defp stop_auto_chain?(state, events, count) do
    state.projection.status == :finished or
      state.steps >= state.max_steps or
      count >= @max_auto_chain or
      notable_events?(events)
  end

  defp notable_events?(events) do
    Enum.any?(events, fn ev ->
      Map.get(ev, :type) in [
        :turn_started,
        :cast_spell,
        :resolve_spell,
        :resolve_ability,
        :counter_stack_object,
        :deal_damage,
        :life_change,
        :declare_attackers,
        :declare_blockers,
        :draw_card,
        :play_land,
        :move_zone,
        :game_ended
      ]
    end)
  end

  defp delay_for_beat(events, proj, trace) do
    if Map.get(proj, :turn_number, 0) == 0 do
      @delay_pregame_ms
    else
      types = MapSet.new(events, &Map.get(&1, :type))
      event_based_delay(types, trace)
    end
  end

  defp event_based_delay(types, trace) do
    cond do
      has_any_event?(types, [:deal_damage, :declare_attackers]) -> @delay_combat_ms
      MapSet.member?(types, :cast_spell) -> @delay_spell_cast_ms
      has_any_event?(types, [:resolve_spell, :counter_stack_object]) -> @delay_resolve_ms
      MapSet.member?(types, :turn_started) -> @delay_turn_start_ms
      trace != nil -> @delay_decision_ms
      true -> @delay_quiet_step_ms
    end
  end

  defp has_any_event?(types, keys), do: Enum.any?(keys, &MapSet.member?(types, &1))

  defp resolve_outcome({:win, winner_pid}, seats) when is_binary(winner_pid) do
    loser_pid = if winner_pid == @seat1, do: @seat2, else: @seat1
    {"win", winner_pid, seats[winner_pid].display_name, loser_pid, seats[loser_pid].display_name}
  end

  defp resolve_outcome(_, _seats), do: {"draw", nil, nil, nil, nil}

  defp infer_category(%Deck{category: :classic}, _), do: :classic
  defp infer_category(_, %Deck{category: :classic}), do: :classic
  defp infer_category(%Deck{category: :custom}, _), do: :custom
  defp infer_category(_, %Deck{category: :custom}), do: :custom
  defp infer_category(_, _), do: :preset

  defp collect_adaptations(%Deck{name: n1, adaptations: a1}, %Deck{name: n2, adaptations: a2}) do
    Enum.map(a1, &"#{n1}: #{&1}") ++ Enum.map(a2, &"#{n2}: #{&1}")
  end

  defp default_replay_id(deck1, deck2, seed, opts) do
    base = Keyword.get(opts, :matchup_id) || "#{deck1.id}-vs-#{deck2.id}"
    suffix = rem(abs(seed), 10_000)
    "#{base}-#{suffix}"
  end
end
