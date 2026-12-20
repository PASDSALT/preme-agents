defmodule PremeAgents.Recorder do
  @moduledoc """
  Synchronously runs a full model-vs-model Magic match on `Preme.Engine` and
  captures every broadcast beat (`projection`, strictly intermediate `frames`,
  `event_log`, `decision` trace, and natural playback `delay_ms`) into a
  self-contained `PremeAgents.Replay` map ready to save as `.json.gz`.

  `mix preme.play` uses this runner for both summary and replay output.
  """

  alias Preme.Engine
  alias Preme.PaymentPlanner
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Projection
  alias Preme.Prompt
  alias PremeAgents.BroadcastProjection
  alias PremeAgents.DecisionClient
  alias PremeAgents.Decks
  alias PremeAgents.Decks.Deck
  alias PremeAgents.Matchup
  alias PremeAgents.ModelContext
  alias PremeAgents.Replay
  alias PremeAgents.SmartPass

  @seat1 "seat1"
  @seat2 "seat2"
  @default_max_turns 100
  @default_max_steps 3_000
  @max_auto_chain 24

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
    run(deck1, deck2, opts, true)
  end

  @doc "Run the same game loop, retaining just the result."
  def play(%Deck{} = deck1, %Deck{} = deck2, opts) do
    with {:ok, game} <- run(deck1, deck2, opts, false), do: {:ok, game.result}
  end

  defp run(deck1, deck2, opts, recording?) do
    store = Keyword.fetch!(opts, :card_store)
    pool = Keyword.fetch!(opts, :pool)
    spec = Matchup.build(deck1, deck2, opts)

    engine_spec = %{
      turn_order: [@seat1, @seat2],
      decks: %{
        @seat1 => Decks.expand_for_engine(spec.seat1.deck, pool),
        @seat2 => Decks.expand_for_engine(spec.seat2.deck, pool)
      },
      seed: spec.seed,
      player_names: %{
        @seat1 => spec.seat1.display_name,
        @seat2 => spec.seat2.display_name
      }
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
        cancelled_actions: MapSet.new(),
        last_decision_action: nil,
        next_decision_id: 1,
        recording?: recording?,
        beats_rev: [],
        beat_count: 0,
        decision_count: 0,
        started_at_ms: System.monotonic_time(:millisecond),
        on_progress: Keyword.get(opts, :on_progress),
        outcome: nil,
        ended_reason: nil,
        stopped?: false
      }

      finished = loop(runner_state)
      {:ok, build_replay(finished, spec, deck1, deck2, opts)}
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
        %{state | outcome: proj.outcome, ended_reason: "normal", stopped?: true}

      proj.turn_number > state.max_turns ->
        %{state | outcome: :draw, ended_reason: "turn limit (#{state.max_turns})", stopped?: true}

      state.steps >= state.max_steps ->
        %{state | outcome: :draw, ended_reason: "step limit (#{state.max_steps})", stopped?: true}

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
    case auto_pay_step(state, pid, prompt, [], [], []) do
      {:ok, state, frames, logs, events} ->
        commit_beat(state, frames, logs, nil, events)

      {:stalled, state, reason} ->
        stop_as_draw(state, reason)
    end
  end

  defp handle_prompt(state, pid, _seat_proj, prompt) do
    cond do
      trivial_empty_combat?(prompt) ->
        apply_and_commit_auto(state, pid, {:respond, prompt.id, %{}})

      match?(%{kind: :opening_hand, options: %{candidates: []}}, prompt) ->
        apply_and_commit_auto(state, pid, {:respond, prompt.id, []})

      match?({:ok, _}, SmartPass.trivial_prompt_answer(prompt)) ->
        {:ok, ans} = SmartPass.trivial_prompt_answer(prompt)
        apply_and_commit_auto(state, pid, {:respond, prompt.id, ans})

      prompt.kind == :pay_optional_cost and not optional_cost_payable?(state, pid, prompt) ->
        apply_and_commit_auto(state, pid, {:respond, prompt.id, false})

      true ->
        dispatch_model_prompt(state, pid, prompt)
    end
  end

  defp dispatch_model_prompt(state, pid, prompt) do
    case narrow_hybrid_prompt(state, pid, prompt) do
      {:auto, only_alt} -> apply_hybrid_and_drain(state, pid, prompt, only_alt)
      :cancel -> cancel_unpayable_hybrid_prompt(state, pid, prompt)
      narrowed_prompt -> decide_and_apply_prompt(state, pid, narrowed_prompt)
    end
  end

  defp handle_priority(%{projection: %{priority_player_id: pid}} = state) when is_binary(pid) do
    legal = legal_actions_for_seat(state, pid)

    cond do
      legal == [] ->
        stop_as_draw(state, "no legal actions")

      SmartPass.auto_pass?(state.projection, pid, legal, state.smart_pass?) ->
        chain_auto_passes(state, pid, [], [], [], 0)

      true ->
        decide_and_apply_priority(state, pid, legal)
    end
  end

  defp handle_priority(state) do
    stop_as_draw(state, "stalled")
  end

  defp decide_and_apply_prompt(state, pid, prompt) do
    seat_proj = Projection.for_player(state.engine_state, pid)
    recent = Map.get(state.recent_events_by_player, pid, [])
    ctx = attach_local_determinizer(Map.fetch!(state.decision_ctxs, pid), state.engine_state, pid)

    {answer, trace, next_ctx} =
      DecisionClient.answer_prompt(seat_proj, prompt, recent, ctx)

    state = put_in(state.decision_ctxs[pid], clear_local_determinizer(next_ctx))
    {state, tagged_trace} = tag_decision(state, trace)
    emit_progress(state, tagged_trace)

    if prompt.kind == :pay_optional_cost and answer == true do
      handle_pay_optional_cost(state, pid, prompt, tagged_trace)
    else
      candidates = build_prompt_candidates(seat_proj, prompt, answer, state.cancelled_actions)
      try_prompt_candidates(state, pid, prompt, candidates, tagged_trace)
    end
  end

  defp handle_pay_optional_cost(state, pid, prompt, trace) do
    case PaymentPlanner.auto_pay(state.engine_state, pid, sources: :all_sources) do
      {:ok, next_gs, raw_events} ->
        {state, frame, logs, events} = commit_transition(state, next_gs, raw_events)
        commit_beat(state, [frame], logs, trace, events)

      {:awaiting_input, _np, _npr, next_gs, raw_events} ->
        {state, frame, logs, events} = commit_transition(state, next_gs, raw_events)
        commit_beat(state, [frame], logs, trace, events)

      {:error, _} ->
        try_prompt_candidates(state, pid, prompt, [true, false], trace)
    end
  end

  defp build_prompt_candidates(seat_proj, prompt, answer, cancelled) do
    {heur_ans, _} = Heuristic.answer_prompt(seat_proj, prompt, [], %{})

    extras =
      case prompt.kind do
        :choose_cast_from_exile -> [heur_ans, :done]
        :pay_optional_cost -> [heur_ans, false]
        :confirm_may -> [heur_ans, false]
        :declare_blockers -> [heur_ans, %{}]
        :declare_attackers -> [heur_ans, %{}]
        _ -> [heur_ans]
      end

    cancel_opt = if engine_prompt_cancellable?(prompt), do: [:cancel], else: []

    ([answer] ++ extras ++ cancel_opt)
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(cancelled, {:prompt_answer, prompt.id, &1}))
  end

  defp try_prompt_candidates(state, _pid, prompt, [], _trace) do
    stop_as_draw(state, "all prompt answers rejected (#{prompt.kind})")
  end

  defp try_prompt_candidates(state, pid, prompt, [ans | rest], trace) do
    state =
      if prompt.kind == :choose_cast_from_exile and ans != :done,
        do: %{state | last_decision_action: {:prompt_answer, prompt.id, ans}},
        else: state

    case apply_engine_action(state, pid, {:respond, prompt.id, ans}) do
      {:ok, state, frame, logs, events} ->
        {state, frames, logs, events} =
          drain_immediate_pay_mana(state, pid, [frame], logs, events)

        commit_beat(state, frames, logs, trace, events)

      {:error, _reason} ->
        try_prompt_candidates(state, pid, prompt, rest, trace)
    end
  end

  defp engine_prompt_cancellable?(%{cancellable?: true}), do: true
  defp engine_prompt_cancellable?(_), do: false

  defp stop_as_draw(state, reason) do
    %{state | outcome: :draw, ended_reason: reason, stopped?: true}
  end

  defp decide_and_apply_priority(state, pid, legal) do
    seat_proj = Projection.for_player(state.engine_state, pid)
    recent = Map.get(state.recent_events_by_player, pid, [])
    ctx = attach_local_determinizer(Map.fetch!(state.decision_ctxs, pid), state.engine_state, pid)

    {action, trace, next_ctx} =
      DecisionClient.choose_action(seat_proj, legal, recent, ctx)

    state =
      state
      |> put_in([:decision_ctxs, pid], clear_local_determinizer(next_ctx))
      |> Map.put(:last_decision_action, action)

    {state, tagged_trace} = tag_decision(state, trace)
    emit_progress(state, tagged_trace)

    case apply_engine_action(state, pid, action) do
      {:ok, state, frame, logs, events} ->
        {state, frames, logs, events} =
          drain_immediate_pay_mana(state, pid, [frame], logs, events)

        commit_beat(state, frames, logs, tagged_trace, events)

      {:error, _reason} ->
        apply_fallback_pass(state, pid, tagged_trace)
    end
  end

  defp apply_fallback_pass(state, pid, trace) do
    case apply_engine_action(state, pid, :pass_priority) do
      {:ok, state, frame, logs, events} ->
        commit_beat(state, [frame], logs, trace, events)

      {:error, reason} ->
        stop_as_draw(state, "action error: #{inspect(reason)}")
    end
  end

  defp apply_and_commit_auto(state, pid, action) do
    case apply_engine_action(state, pid, action) do
      {:ok, state, frame, logs, events} ->
        commit_beat(state, [frame], logs, nil, events)

      {:error, reason} ->
        stop_as_draw(state, "auto error: #{inspect(reason)}")
    end
  end

  defp chain_auto_passes(state, pid, frames_acc, logs_acc, events_acc, count) do
    case apply_engine_action(state, pid, :pass_priority) do
      {:ok, state, frame, logs, events} ->
        all_frames = frames_acc ++ [frame]
        all_logs = logs_acc ++ logs
        all_events = events_acc ++ events

        if stop_auto_chain?(state, events, count) do
          commit_beat(state, all_frames, all_logs, nil, all_events)
        else
          continue_auto_chain(state, all_frames, all_logs, all_events, count + 1)
        end

      {:error, reason} ->
        state
        |> commit_beat(frames_acc, logs_acc, nil, events_acc)
        |> stop_as_draw("auto-pass failed: #{inspect(reason)}")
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
    cond do
      trivial_empty_combat?(prompt) ->
        submit_auto_burst(state, pid, {:respond, prompt.id, %{}}, frames, logs, events)

      match?(%{kind: :opening_hand, options: %{candidates: []}}, prompt) ->
        submit_auto_burst(state, pid, {:respond, prompt.id, []}, frames, logs, events)

      true ->
        commit_beat(state, frames, logs, nil, events)
    end
  end

  defp submit_auto_burst(state, pid, action, frames_acc, logs_acc, events_acc) do
    case apply_engine_action(state, pid, action) do
      {:ok, state, frame, logs, events} ->
        commit_beat(state, frames_acc ++ [frame], logs_acc ++ logs, nil, events_acc ++ events)

      {:error, reason} ->
        state
        |> commit_beat(frames_acc, logs_acc, nil, events_acc)
        |> stop_as_draw("auto-pass failed: #{inspect(reason)}")
    end
  end

  defp drain_immediate_pay_mana(state, pid, frames, logs, events) do
    case active_prompt(state.engine_state, state.projection) do
      {:prompt, ^pid, _seat_proj, %{kind: :pay_mana} = prompt} ->
        case auto_pay_step(state, pid, prompt, frames, logs, events) do
          {:ok, next_state, next_frames, next_logs, next_events} ->
            {next_state, next_frames, next_logs, next_events}

          {:stalled, next_state, reason} ->
            {stop_as_draw(next_state, reason), frames, logs, events}
        end

      _ ->
        {state, frames, logs, events}
    end
  end

  defp auto_pay_step(state, pid, prompt, frames, logs, events) do
    exclude_oid = manland_self_animation_oid(state)

    case try_auto_pay(state.engine_state, pid, exclude_oid) do
      {:ok, next_gs, raw_events} ->
        {state, frame, step_logs, step_events} = commit_transition(state, next_gs, raw_events)
        {:ok, state, frames ++ [frame], logs ++ step_logs, events ++ step_events}

      :error ->
        maybe_cancel_unpayable_prompt(state, pid, prompt, frames, logs, events)
    end
  end

  defp manland_self_animation_oid(%{
         last_decision_action: {:activate_ability, oid, _ab_id},
         projection: proj
       })
       when is_integer(oid) do
    case Enum.find(Map.get(proj, :battlefield, []), &(&1.object_id == oid)) do
      %{types: types} -> if(:land in types, do: oid, else: nil)
      _ -> nil
    end
  end

  defp manland_self_animation_oid(_state), do: nil

  defp maybe_cancel_unpayable_prompt(state, pid, prompt, frames, logs, events) do
    engine_prompt = Map.get(state.engine_state, :pending_prompt)
    cancellable? = match?(%Prompt{}, engine_prompt) and Prompt.cancellable?(engine_prompt)

    if cancellable? do
      cancel_pay_mana_prompt(state, pid, prompt.id, frames, logs, events)
    else
      {:stalled, state, "unpayable non-cancellable mana prompt"}
    end
  end

  defp cancel_pay_mana_prompt(state, pid, prompt_id, frames, logs, events) do
    cancelled_action = state.last_decision_action

    case apply_engine_action(state, pid, {:respond, prompt_id, :cancel}) do
      {:ok, next_state, frame, step_logs, step_events} ->
        next_state = remember_cancelled(next_state, cancelled_action)
        {:ok, next_state, frames ++ [frame], logs ++ step_logs, events ++ step_events}

      {:error, reason} ->
        {:stalled, state, "cancel pay_mana failed: #{inspect(reason)}"}
    end
  end

  defp remember_cancelled(state, nil), do: state

  defp remember_cancelled(state, action) do
    %{state | cancelled_actions: MapSet.put(state.cancelled_actions, action)}
  end

  defp try_auto_pay(engine_state, pid, exclude_oid \\ nil)

  defp try_auto_pay(engine_state, pid, exclude_oid) when is_integer(exclude_oid) do
    filter = fn obj, _chars, _ab -> obj.object_id != exclude_oid end

    case try_auto_pay_with_opts(engine_state, pid, source_filter: filter) do
      {:ok, _, _} = ok -> ok
      :error -> try_auto_pay_with_opts(engine_state, pid, [])
    end
  end

  defp try_auto_pay(engine_state, pid, _exclude_oid) do
    try_auto_pay_with_opts(engine_state, pid, [])
  end

  defp try_auto_pay_with_opts(engine_state, pid, extra_opts) do
    case PaymentPlanner.auto_pay(engine_state, pid, Keyword.put(extra_opts, :sources, :auto)) do
      {:ok, ns, evs} ->
        {:ok, ns, evs}

      {:awaiting_input, _np, _npr, ns, evs} ->
        {:ok, ns, evs}

      {:error, _} ->
        case PaymentPlanner.auto_pay(
               engine_state,
               pid,
               Keyword.put(extra_opts, :sources, :all_sources)
             ) do
          {:ok, ns, evs} -> {:ok, ns, evs}
          {:awaiting_input, _np, _npr, ns, evs} -> {:ok, ns, evs}
          _ -> :error
        end
    end
  rescue
    _ -> :error
  end

  defp apply_engine_action(state, pid, action) do
    case Engine.handle_action(state.engine_state, pid, action, card_store: state.card_store) do
      {:ok, next_gs, raw_events} ->
        {s, f, l, e} = commit_transition(state, next_gs, raw_events)
        {:ok, s, f, l, e}

      {:awaiting_input, _np, _npr, next_gs, raw_events} ->
        {s, f, l, e} = commit_transition(state, next_gs, raw_events)
        {:ok, s, f, l, e}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp commit_transition(state, next_gs, raw_events) do
    before_gs = state.engine_state
    next_seq = state.seq + 1
    next_proj = BroadcastProjection.for_broadcast(next_gs, @seat1, @seat2)
    filtered = BroadcastProjection.filter_events(raw_events, before_gs, next_gs, @seat1, @seat2)

    step_logs =
      filtered
      |> Enum.with_index()
      |> Enum.map(fn {ev, idx} -> %{seq: next_seq, index: idx, event: ev} end)

    frame = %{
      seq: next_seq,
      projection: next_proj,
      event_log: step_logs
    }

    p1_evs = Projection.filter_events(raw_events, before_gs, next_gs, @seat1)
    p2_evs = Projection.filter_events(raw_events, before_gs, next_gs, @seat2)

    recent_by_player = %{
      @seat1 => Enum.take(Map.get(state.recent_events_by_player, @seat1, []) ++ p1_evs, -80),
      @seat2 => Enum.take(Map.get(state.recent_events_by_player, @seat2, []) ++ p2_evs, -80)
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

  defp build_replay(state, spec, deck1, deck2, opts) do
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
      recorded_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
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

  defp attach_local_determinizer(%{backend: :local} = ctx, engine_state, viewer_id) do
    Map.put(ctx, :determinize_fn, fn det_seed ->
      determinize_engine_state(engine_state, viewer_id, det_seed)
    end)
  end

  defp attach_local_determinizer(ctx, _engine_state, _viewer_id), do: ctx

  defp clear_local_determinizer(ctx) do
    ctx
    |> Map.put(:determinize_fn, nil)
    |> Map.delete(:current_proj)
    |> Map.delete(:current_kind)
    |> Map.delete(:current_items)
  end

  # Hidden-information-safe determinization for local lookahead/ISMCTS:
  # Reshuffles opponent's unseen {hand ++ library} back into {hand (same size), library}
  # and reshuffles viewer's own library, keeping viewer's hand and all public zones intact.
  defp determinize_engine_state(gs, viewer_id, det_seed) do
    opp_id = Enum.find(gs.turn_order, &(&1 != viewer_id))
    rng = :rand.seed_s(:exsss, det_seed)

    opp_hand_key = {:hand, opp_id}
    opp_lib_key = {:library, opp_id}
    my_lib_key = {:library, viewer_id}

    opp_hand = Map.get(gs.zones, opp_hand_key, [])
    opp_lib = Map.get(gs.zones, opp_lib_key, [])
    opp_hand_n = length(opp_hand)

    {shuffled_opp, rng} = det_shuffle(opp_hand ++ opp_lib, rng)
    {new_opp_hand, new_opp_lib} = Enum.split(shuffled_opp, opp_hand_n)

    my_lib = Map.get(gs.zones, my_lib_key, [])
    {new_my_lib, rng} = det_shuffle(my_lib, rng)

    new_zones =
      gs.zones
      |> Map.put(opp_hand_key, new_opp_hand)
      |> Map.put(opp_lib_key, new_opp_lib)
      |> Map.put(my_lib_key, new_my_lib)

    new_objects =
      gs.objects
      |> reassign_zone(new_opp_hand, opp_hand_key)
      |> reassign_zone(new_opp_lib, opp_lib_key)
      |> reassign_zone(new_my_lib, my_lib_key)

    %{gs | zones: new_zones, objects: new_objects, rng: rng}
  end

  defp det_shuffle(list, rng) do
    {tagged, rng2} =
      Enum.map_reduce(list, rng, fn x, r ->
        {u, r2} = :rand.uniform_s(r)
        {{u, x}, r2}
      end)

    {tagged |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), rng2}
  end

  defp reassign_zone(objects, oids, zone) do
    Enum.reduce(oids, objects, fn oid, acc ->
      case Map.fetch(acc, oid) do
        {:ok, obj} when is_map(obj) ->
          updated = if Map.has_key?(obj, :zone), do: %{obj | zone: zone}, else: obj
          Map.put(acc, oid, updated)

        _ ->
          acc
      end
    end)
  end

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
      pacer_pid: pacer_pid,
      http_fun: Keyword.get(opts, :http_fun)
    ]

    DecisionClient.new_ctx(Keyword.merge(base_opts, extra_client_opts))
  end

  defp optional_cost_payable?(state, pid, %{options: %{has_x?: true}}) do
    seat_proj = Projection.for_player(state.engine_state, pid)
    PremeAgents.ActionDedup.total_available_mana(seat_proj, pid) > 0
  end

  defp optional_cost_payable?(state, pid, prompt) do
    case PaymentPlanner.auto_pay(state.engine_state, pid, sources: :all_sources) do
      {:ok, _, _} ->
        true

      {:awaiting_input, _, _, _, _} ->
        true

      {:error, _} ->
        case Engine.handle_action(state.engine_state, pid, {:respond, prompt.id, true},
               card_store: state.card_store
             ) do
          {:ok, _, _} -> true
          {:awaiting_input, _, _, _, _} -> true
          {:error, _} -> false
        end
    end
  rescue
    _ -> true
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

  defp cancel_unpayable_hybrid_prompt(state, pid, prompt) do
    cancelled_action = state.last_decision_action

    case apply_engine_action(state, pid, {:respond, prompt.id, :cancel}) do
      {:ok, next_state, frame, logs, events} ->
        next_state = remember_cancelled(next_state, cancelled_action)
        commit_beat(next_state, [frame], logs, nil, events)

      {:error, reason} ->
        stop_as_draw(state, "cancel hybrid error: #{inspect(reason)}")
    end
  end

  defp legal_actions_for_seat(state, pid) do
    {legal, stats} = Engine.legal_actions_with_stats(state.engine_state, pid)
    seat_proj = Projection.for_player(state.engine_state, pid)

    legal
    |> Enum.reject(&MapSet.member?(state.cancelled_actions, &1))
    |> PremeAgents.ActionDedup.prune_unpayable_unsure(stats.unsure_actions, seat_proj, pid)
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
    case apply_engine_action(state, pid, {:respond, prompt.id, alt}) do
      {:ok, state, frame, logs, events} ->
        {state, frames, logs, events} =
          drain_immediate_pay_mana(state, pid, [frame], logs, events)

        commit_beat(state, frames, logs, nil, events)

      {:error, reason} ->
        stop_as_draw(state, "auto hybrid error: #{inspect(reason)}")
    end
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

        case seat_proj.pending_prompt do
          %{id: _} = prompt -> {:prompt, pid, seat_proj, prompt}
          _ -> :none
        end

      _ ->
        :none
    end
  end

  defp trivial_empty_combat?(%{kind: k, options: %{candidates: []}})
       when k in [:declare_attackers, :declare_blockers],
       do: true

  defp trivial_empty_combat?(_), do: false

  defp can_auto_pass_seat?(state, pid) do
    legal = legal_actions_for_seat(state, pid)
    SmartPass.auto_pass?(state.projection, pid, legal, state.smart_pass?)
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
        :damage_dealt,
        :attackers_declared,
        :blockers_declared,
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
      has_any_event?(types, [:damage_dealt, :attackers_declared]) -> @delay_combat_ms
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
