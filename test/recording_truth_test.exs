defmodule PremeAgents.RecordingTruthTest do
  use ExUnit.Case
  alias Preme.{CardStore, Engine, Projection}
  alias Preme.Playtest.Attempt
  alias PremeAgents.{Demo, ModelContext, Replay}

  @tracked ~w(declare_attackers declare_blockers deal_damage life_change)a
  @ignored ~w(action_cancelled add_counter add_mana add_player_counter attach_permanent
    became_plotted become_renowned card_foretold cards_shown control_changed create_emblem
    create_spell_copy create_token destroy_permanent discard_card draw_card empty_mana_pool
    explore_completed game_ended investigate library_bottom_put library_top_put mulligan_decision
    phase_changed phase_in phase_out player_conceded player_lost player_won regenerate_permanent
    remove_counter remove_player_counter resolve_ability resolve_spell retarget_stack_object
    scry_completed shuffle_library spend_mana starting_player_chosen step_changed surveil_completed
    tap_permanent trigger_queued trigger_removed trigger_stacked turn_started turned_face_up
    unattach_permanent untap_permanent)a

  test "every projected event in play is classified" do
    {a, b, opts} = Demo.setup()
    {:ok, r} = PremeAgents.record(a, b, [seed: 43] ++ opts)
    check_types(for beat <- r.beats, entry <- beat.event_log, do: entry.event)
  end

  defp check_types(events) do
    unknown =
      events
      |> Enum.map(& &1.type)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(ModelContext.recent_event_types(), &1))

    assert unknown -- @ignored == []
  end

  @tag :tmp_dir
  test "real engine games show combat in player observations and preserve the event and action log",
       %{tmp_dir: dir} do
    views =
      for seed <- 1..3 do
        r = check_game(Demo.setup(), seed, dir)

        for beat <- r.beats,
            d = beat.decision,
            req <- d.prompt_requests,
            [_, recent] <- [String.split(req.observation, "RECENT PLAYS:\n")],
            do: hd(String.split(recent, "\n\n"))
      end

    text = List.flatten(views) |> Enum.join("\n")
    for phrase <- [" attacked (", " blocked (", " dealt "], do: assert(text =~ phrase)
  end

  # Set all three paths to repeat the real-card gate with a local card store.
  if System.get_env("D1_CARD_ROOT") do
    @tag timeout: :infinity, tmp_dir: true
    test "twenty seeded real-card recordings agree with independent engine replays", %{
      tmp_dir: dir
    } do
      {:ok, setup} =
        PremeAgents.load(
          System.fetch_env!("D1_CARD_ROOT"),
          System.fetch_env!("D1_DECK_A"),
          System.fetch_env!("D1_DECK_B")
        )

      for seed <- 1..20 do
        r = check_game(setup, seed, dir)

        IO.puts(
          "seed #{seed} passed, #{r.result.decision_count} decisions, #{r.result.substitutions} substitutions"
        )
      end
    end
  end

  defp check_game({a, b, opts}, seed, dir) do
    :rand.seed(:exsss, {seed, 2, 3})
    local = [local_scorer: &random_answers/1]

    options =
      [
        seed: seed,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts: local,
        seat2_client_opts: local
      ] ++ opts

    {:ok, recording, diag} = PremeAgents.record_with_diagnostics(a, b, options)
    assert diag.status == :finished
    path = Path.join(dir, "game-#{seed}.json.gz")
    {:ok, _} = Replay.save!(recording, path)
    {:ok, r} = Replay.load(path)
    assert Map.delete(r, :file_size_bytes) == recording
    successful = Enum.filter(diag.attempts, &(&1.step_after > &1.step_before))
    assert Enum.map(successful, &{&1.player_id, &1.action}) == diag.action_log
    actions = Enum.group_by(successful, & &1.decision_ref, &{&1.player_id, &1.action})

    for beat <- r.beats, d = beat.decision do
      unless d.substituted? do
        assert {d.player_id, d.applied_action} in Map.get(actions, d.id, [])

        assert d.applied_action == d.attempted_action or
                 match?(
                   {{:respond, _, true}, :auto_pay_optional},
                   {d.attempted_action, d.applied_action}
                 )
      end
    end

    store = opts[:card_store]

    spec = %{
      turn_order: diag.turn_order,
      decks: diag.decks,
      seed: seed,
      player_names: Map.new(r.seats, fn {id, seat} -> {id, seat.display_name} end),
      predefined_tokens: CardStore.predefined_tokens(store)
    }

    {:awaiting_input, _, _, initial, _} = Engine.new_game(spec)

    {events, final} =
      Enum.map_reduce(successful, initial, fn att, gs ->
        {:ok, next, raw} =
          Attempt.run(gs, att.player_id, att.action,
            card_store: store,
            manland_exclude_oid: att.manland_exclude_oid
          )

        projected = Projection.filter_events(raw, gs, next, "seat1")
        check_types(projected)
        tracked = for ev <- projected, ev.type in @tracked, do: {att.step_after + 1, ev}
        {tracked, next}
      end)

    assert final.status == :finished

    logged =
      for beat <- r.beats,
          entry <- beat.event_log,
          entry.event.type in @tracked,
          do: {entry.seq, entry.event}

    assert logged == List.flatten(events)
    r
  end

  defp random_answers(req) do
    answers =
      Map.new(req.questions, fn {key, q} ->
        answer =
          case q["type"] do
            "choice" ->
              weights = Map.new(q["criteria"], fn {k, _} -> {k, :rand.uniform()} end)
              total = Enum.sum(Map.values(weights))
              %{"probabilities" => Map.new(weights, fn {k, w} -> {k, w / total} end)}

            "noul" ->
              %{"noul" => :rand.uniform()}

            "score" ->
              %{"score" => 4 * :rand.uniform()}
          end

        {key, answer}
      end)

    {:ok, answers}
  end
end
