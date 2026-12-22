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
    games = for seed <- 1..3, do: check_game(Demo.setup(), seed, dir)

    blocker_decisions =
      for r <- games,
          beat <- r.beats,
          d = beat.decision,
          d.kind == :blockers,
          do: d

    assert blocker_decisions != []

    views =
      for r <- games,
          beat <- r.beats,
          d = beat.decision,
          req <- d.prompt_requests,
          [_, recent] <- [String.split(req.observation, "RECENT PLAYS:\n")],
          do: hd(String.split(recent, "\n\n"))

    text = Enum.join(views, "\n")
    for phrase <- [" attacked (", " blocked (", " dealt "], do: assert(text =~ phrase)
  end

  @tag :tmp_dir
  test "history retains combat and damage across more than 10 events between a player's decisions",
       %{tmp_dir: dir} do
    alias Preme.{CardDefinition, CardStore}
    alias Preme.Deck.Pool
    alias PremeAgents.Decks.Deck

    land = %CardDefinition{
      oracle_id: "hist-land",
      name: "Plain Field",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Mountain"],
      supported?: true
    }

    {:ok, zero_cost} = Preme.ManaCost.parse("{0}")
    {:ok, expensive_cost} = Preme.ManaCost.parse("{7}")

    # Zero-mana haste 1/1s let seat2 cast many creatures and deal damage in one turn
    # while seat1 has no instants or blockers (generating >10 meaningful plays + dozens of raw events).
    haste_bugs =
      for i <- 1..10 do
        %CardDefinition{
          oracle_id: "hist-bug-#{i}",
          name: "Swarm Bug #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero_cost,
          power: 1,
          toughness: 1,
          abilities: [%{kind: :keyword, keywords: [:haste], id: {:line, 1}, line: 1}],
          supported?: true
        }
      end

    slow_vanillas =
      for i <- 1..5 do
        %CardDefinition{
          oracle_id: "hist-slow-#{i}",
          name: "Slow Golem #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 7,
          mana_cost: expensive_cost,
          power: 5,
          toughness: 5,
          supported?: true
        }
      end

    store = CardStore.new([land | slow_vanillas ++ haste_bugs])
    pool = Pool.from_supported(store)

    slow_deck = %Deck{
      id: "slow",
      name: "Slow",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: [
        %{card: land.name, count: 40} | Enum.map(slow_vanillas, &%{card: &1.name, count: 4})
      ],
      total_cards: 60
    }

    swarm_deck = %Deck{
      id: "swarm",
      name: "Swarm",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: [%{card: land.name, count: 20} | Enum.map(haste_bugs, &%{card: &1.name, count: 4})],
      total_cards: 60
    }

    setup = {slow_deck, swarm_deck, [card_store: store, pool: pool]}
    r = check_game(setup, 7, dir)

    # Confirm a player actually saw a burst of >10 recent plays in a single observation,
    # so cutting the history window to 10 events would drop earlier combat/damage events.
    max_plays_in_view =
      for beat <- r.beats,
          d = beat.decision,
          req <- d.prompt_requests,
          [_, recent] <- [String.split(req.observation, "RECENT PLAYS:\n")],
          block = hd(String.split(recent, "\n\n")) do
        block
        |> String.split("\n", trim: true)
        |> Enum.map(fn line -> line |> String.split("; ") |> length() end)
        |> Enum.sum()
      end
      |> Enum.max(fn -> 0 end)

    assert max_plays_in_view > 10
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

    assert r.result.seat_stats["seat1"].fallbacks == 0
    assert r.result.seat_stats["seat2"].fallbacks == 0

    for beat <- r.beats, d = beat.decision do
      refute d.fallback?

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

    {step_records, final} =
      Enum.map_reduce(successful, initial, fn att, gs ->
        {:ok, next, raw} =
          Attempt.run(gs, att.player_id, att.action,
            card_store: store,
            manland_exclude_oid: att.manland_exclude_oid
          )

        seq = att.step_after + 1
        p1 = Projection.filter_events(raw, gs, next, "seat1")
        p2 = Projection.filter_events(raw, gs, next, "seat2")
        check_types(p1)
        check_types(p2)
        tracked1 = for ev <- p1, ev.type in @tracked, do: {seq, ev}
        tracked2 = for ev <- p2, ev.type in @tracked, do: {seq, ev}
        {{seq, tracked1, tracked2}, next}
      end)

    assert final.status == :finished

    logged =
      for beat <- r.beats,
          entry <- beat.event_log,
          entry.event.type in @tracked,
          do: {entry.seq, entry.event}

    assert logged == Enum.flat_map(step_records, &elem(&1, 1))

    seat_tracked_by_seq = %{
      "seat1" =>
        Map.new(step_records, fn {seq, t1, _t2} -> {seq, Enum.map(t1, &elem(&1, 1))} end),
      "seat2" => Map.new(step_records, fn {seq, _t1, t2} -> {seq, Enum.map(t2, &elem(&1, 1))} end)
    }

    assert_every_new_tracked_event_seen(r.beats, seat_tracked_by_seq)
    r
  end

  defp assert_every_new_tracked_event_seen(beats, seat_tracked_by_seq) do
    Enum.reduce(beats, %{"seat1" => [], "seat2" => []}, fn beat, pending ->
      pending =
        case beat.decision do
          %{player_id: pid, prompt_requests: [%{observation: obs} | _]} ->
            expected = Map.fetch!(pending, pid)

            if expected != [] do
              recent_lines = extract_recent_play_entries(obs)
              assert_submultiset(expected, recent_lines, pid, beat.index)
            end

            Map.put(pending, pid, [])

          _ ->
            pending
        end

      beat_seqs = beat.event_log |> Enum.map(& &1.seq) |> Enum.uniq()

      Enum.reduce(["seat1", "seat2"], pending, fn pid, acc ->
        new_phrases =
          beat_seqs
          |> Enum.flat_map(&Map.get(seat_tracked_by_seq[pid], &1, []))
          |> Enum.map(&expected_tracked_phrase/1)
          |> Enum.reject(&is_nil/1)

        Map.update!(acc, pid, &(&1 ++ new_phrases))
      end)
    end)
  end

  defp extract_recent_play_entries(obs) do
    case String.split(obs, "RECENT PLAYS:\n", parts: 2) do
      [_, rest] ->
        rest
        |> String.split("\n\n", parts: 2)
        |> hd()
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          line
          |> String.trim()
          |> String.replace(~r/^T\d+:\s*/, "")
          |> String.split("; ")
        end)

      _ ->
        []
    end
  end

  defp assert_submultiset(expected, actual, pid, beat_index) do
    exp_counts = Enum.frequencies(expected)
    act_counts = Enum.frequencies(actual)

    for {phrase, needed} <- exp_counts do
      seen = Map.get(act_counts, phrase, 0)

      assert seen >= needed,
             "#{pid} at beat #{beat_index} missed #{needed - seen}x #{inspect(phrase)} in RECENT PLAYS: #{inspect(actual)}"
    end
  end

  defp expected_tracked_phrase(%{
         type: :declare_attackers,
         player_id: pid,
         attackers: [_ | _] = atks
       }),
       do: "#{pid} attacked (#{length(atks)})"

  defp expected_tracked_phrase(%{
         type: :declare_blockers,
         player_id: pid,
         blockers: [_ | _] = blks
       }),
       do: "#{pid} blocked (#{length(Enum.uniq_by(blks, & &1.blocker))})"

  defp expected_tracked_phrase(%{type: :deal_damage, amount: amt} = ev)
       when is_integer(amt) and amt > 0 do
    src =
      get_in(ev, [:card, :name]) ||
        get_in(ev, [:source, :name]) ||
        ev[:name] || ev[:source_name] || "damage"

    tgt =
      case ev.target do
        %{kind: :player, player_id: pid} -> " to #{pid}"
        %{kind: :object, name: name} when is_binary(name) -> " to #{name}"
        {:player, pid} -> " to #{pid}"
        pid when is_binary(pid) or is_atom(pid) -> " to #{pid}"
        _ -> ""
      end

    "#{src} dealt #{amt}#{tgt}"
  end

  defp expected_tracked_phrase(%{type: :life_change, reason: :damage}), do: nil

  defp expected_tracked_phrase(%{
         type: :life_change,
         player_id: pid,
         delta: delta,
         new_life: life
       })
       when delta != 0 do
    verb = if delta > 0, do: "gained", else: "lost"
    "#{pid} #{verb} #{abs(delta)} life (now #{life})"
  end

  defp expected_tracked_phrase(_), do: nil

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
