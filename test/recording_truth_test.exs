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

  @tag :tmp_dir
  test "recorder expands recent history past 14 and 40 plays for both prompts and priority, then marks plays seen",
       %{tmp_dir: dir} do
    alias Preme.{CardDefinition, CardStore}
    alias Preme.Deck.Pool
    alias PremeAgents.Decks.Deck

    land = %CardDefinition{
      oracle_id: "burst-land",
      name: "Plain Field",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Plains"],
      supported?: true
    }

    {:ok, zero_cost} = Preme.ManaCost.parse("{0}")

    gain_ab = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      text: "{0}: You gain 1 life.",
      cost: [{:mana, zero_cost}],
      effect: {:change_life, :gain, :controller, 1}
    }

    haste_ab = %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:haste]}

    # 15 distinct 0-mana haste 1/1 creatures with "{0}: You gain 1 life." so seat2 always opens with one.
    engines =
      for i <- 1..15 do
        %CardDefinition{
          oracle_id: "burst-engine-#{i}",
          name: "Life Engine #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero_cost,
          power: 1,
          toughness: 1,
          abilities: [gain_ab, haste_ab],
          supported?: true
        }
      end

    # 0-mana 0/4 Walls for seat1 so seat1 gets a :declare_blockers prompt on turn 2, plus 7-mana blanks.
    walls =
      for i <- 1..10 do
        %CardDefinition{
          oracle_id: "burst-wall-#{i}",
          name: "Guard Wall #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero_cost,
          power: 0,
          toughness: 4,
          supported?: true
        }
      end

    store = CardStore.new([land | engines ++ walls])
    pool = Pool.from_supported(store)

    seat1_deck = %Deck{
      id: "seat1-walls",
      name: "Walls",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: [%{card: land.name, count: 20}] ++ Enum.map(walls, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    seat2_deck = %Deck{
      id: "seat2-engines",
      name: "Engines",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: Enum.map(engines, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    pick_matching = fn criteria, pred ->
      {k, _} = Enum.find(criteria, fn {_k, desc} -> pred.(desc) end) || hd(Map.to_list(criteria))
      probs = Map.new(criteria, fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)
      %{"choice" => k, "probabilities" => probs}
    end

    seat1_scorer = fn req ->
      answers =
        Map.new(req.questions, fn {qkey, q} ->
          ans =
            case {q["type"], req.kind} do
              {"noul", :mulligan} ->
                %{"noul" => 0.99}

              {"choice", :play_draw} ->
                pick_matching.(q["criteria"], &String.contains?(&1, "Play first"))

              {"choice", :blockers} ->
                pick_matching.(q["criteria"], &String.starts_with?(&1, "Do not block"))

              {"choice", :priority} ->
                turn = req.proj.turn_number
                has_wall? = Enum.any?(req.proj.battlefield, &(&1.controller_id == "seat1"))

                cond do
                  turn == 1 and not has_wall? and
                      Enum.any?(q["criteria"], fn {_, d} -> String.contains?(d, "Guard Wall") end) ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Guard Wall"))

                  turn >= 3 and
                      Enum.any?(q["criteria"], fn {_, d} -> String.contains?(d, "Play") end) ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Play"))

                  true ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Pass priority"))
                end

              {"choice", _} ->
                pick_matching.(q["criteria"], fn _ -> true end)

              {"noul", _} ->
                %{"noul" => 0.1}

              {"score", _} ->
                %{"score" => 2}
            end

          {qkey, ans}
        end)

      {:ok, answers}
    end

    seat2_scorer = fn req ->
      answers =
        Map.new(req.questions, fn {qkey, q} ->
          ans =
            case {q["type"], req.kind} do
              {"noul", :mulligan} ->
                %{"noul" => 0.99}

              {"choice", :play_draw} ->
                pick_matching.(q["criteria"], &String.contains?(&1, "Draw first"))

              {"choice", :attackers} ->
                if req.proj.turn_number == 2 do
                  pick_matching.(q["criteria"], &String.starts_with?(&1, "Attack"))
                else
                  pick_matching.(q["criteria"], &String.starts_with?(&1, "Do not attack"))
                end

              {"choice", :priority} ->
                life = get_in(req.proj, [:players, "seat2", :life]) || 20
                turn = req.proj.turn_number
                has_engine? = Enum.any?(req.proj.battlefield, &(&1.controller_id == "seat2"))
                stack_empty? = req.proj.stack == []

                cond do
                  turn == 2 and not has_engine? ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Life Engine"))

                  turn == 2 and stack_empty? and life < 45 and
                      Enum.any?(q["criteria"], fn {_, d} -> String.contains?(d, "Activate") end) ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Activate"))

                  turn == 4 and stack_empty? and life < 70 and
                      Enum.any?(q["criteria"], fn {_, d} -> String.contains?(d, "Activate") end) ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Activate"))

                  true ->
                    pick_matching.(q["criteria"], &String.contains?(&1, "Pass priority"))
                end

              {"choice", _} ->
                pick_matching.(q["criteria"], fn _ -> true end)

              {"noul", _} ->
                %{"noul" => 0.1}

              {"score", _} ->
                %{"score" => 2}
            end

          {qkey, ans}
        end)

      {:ok, answers}
    end

    {:ok, recording, diag} =
      PremeAgents.record_with_diagnostics(seat1_deck, seat2_deck,
        seed: 1,
        max_turns: 5,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts: [local_scorer: seat1_scorer],
        seat2_client_opts: [local_scorer: seat2_scorer]
      )

    path = Path.join(dir, "burst.json.gz")
    {:ok, _} = Replay.save!(recording, path)
    {:ok, r} = Replay.load(path)
    assert r.result.seat_stats["seat1"].fallbacks == 0
    assert r.result.seat_stats["seat2"].fallbacks == 0
    assert diag.status == :turn_limit

    seat1_decisions =
      for beat <- r.beats,
          d = beat.decision,
          d != nil and d.player_id == "seat1" and d.prompt_requests != [] do
        entries = extract_recent_play_entries(hd(d.prompt_requests).observation)
        {d.turn, d.kind, entries}
      end

    # Prompt decision on T2 saw the entire 50-play burst (>40 plays, past both 14 and 40 limits).
    {2, :blockers, prompt_entries} =
      Enum.find(seat1_decisions, &match?({2, :blockers, _}, &1))

    assert length(prompt_entries) > 45
    assert {2, "seat2 gained 1 life (now 21)"} in prompt_entries
    assert {2, "seat2 gained 1 life (now 45)"} in prompt_entries
    assert {2, "seat2 attacked (1)"} in prompt_entries

    # After the T2 prompt marked plays seen, T3's first priority decision shrinks back to <= 14 plays.
    {3, :priority, t3_entries} =
      Enum.find(seat1_decisions, &match?({3, :priority, _}, &1))

    assert length(t3_entries) <= 14

    # Priority decision on T5 saw the entire T4 50-play burst (>40 plays).
    t5_priorities = Enum.filter(seat1_decisions, &match?({5, :priority, _}, &1))
    assert [{5, :priority, t5_first}, {5, :priority, t5_second} | _] = t5_priorities
    assert length(t5_first) > 45
    assert {4, "seat2 gained 1 life (now 46)"} in t5_first
    assert {4, "seat2 gained 1 life (now 70)"} in t5_first

    # After T5's first priority decision marked plays seen, the next decision shrinks back to <= 14 plays.
    assert length(t5_second) <= 14
  end

  @tag :tmp_dir
  test "face-down multi-blocker counts as blocked (1) while two face-down blockers count as blocked (2) against raw engine events",
       %{tmp_dir: dir} do
    alias Preme.{CardDefinition, CardStore}
    alias Preme.Deck.Pool
    alias PremeAgents.Decks.Deck

    land = %CardDefinition{
      oracle_id: "fd-land",
      name: "Plain Field",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Plains"],
      supported?: true
    }

    {:ok, zero_cost} = Preme.ManaCost.parse("{0}")

    haste_ab = %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}

    attackers =
      for i <- 1..10 do
        %CardDefinition{
          oracle_id: "fd-atk-#{i}",
          name: "Swift Scout #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero_cost,
          power: 1,
          toughness: 1,
          abilities: [haste_ab],
          supported?: true
        }
      end

    extra_guards =
      for i <- 1..8 do
        %CardDefinition{
          oracle_id: "fd-extra-guard-#{i}",
          name: "Extra Guard #{i}",
          layout: "normal",
          types: [:enchantment],
          mana_value: 0,
          mana_cost: zero_cost,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:and, [:permanent, {:type, :creature}]},
              modifications: [{:rule, {:block_additional, 1}}],
              source_zones: [:battlefield]
            }
          ],
          supported?: true
        }
      end

    manifests =
      for i <- 1..7 do
        %CardDefinition{
          oracle_id: "fd-manifest-#{i}",
          name: "Manifest Call #{i}",
          layout: "normal",
          types: [:sorcery],
          mana_value: 0,
          mana_cost: zero_cost,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:manifest, :controller, {:library_top, 1}, %{}}
            }
          ],
          supported?: true
        }
      end

    store = CardStore.new([land | attackers ++ extra_guards ++ manifests])
    pool = Pool.from_supported(store)

    atk_deck = %Deck{
      id: "fd-atk-deck",
      name: "Attackers",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: [%{card: land.name, count: 20} | Enum.map(attackers, &%{card: &1.name, count: 4})],
      total_cards: 60
    }

    single_fd_deck = %Deck{
      id: "fd-single-deck",
      name: "Single Face-Down",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        Enum.map(extra_guards, &%{card: &1.name, count: 4}) ++
          Enum.map(manifests, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    pick_matching = fn criteria, pred ->
      {k, _} = Enum.find(criteria, fn {_k, desc} -> pred.(desc) end) || hd(Map.to_list(criteria))
      probs = Map.new(criteria, fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)
      %{"choice" => k, "probabilities" => probs}
    end

    # Run both scenarios:
    # 1) 1 face-down creature (with Extra Guard) blocking 2 attackers -> "seat1 blocked (1)"
    # 2) 2 face-down creatures each blocking 1 attacker -> "seat1 blocked (2)"
    for {label, want_fd_creatures, expected_count} <- [
          {"one_fd_blocks_two", 1, 1},
          {"two_fd_block_one_each", 2, 2}
        ] do
      seat1_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qkey, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching.(q["criteria"], &String.contains?(&1, "Play first"))

                {"choice", :blockers} ->
                  # Pick a plan that blocks 2 attackers with exactly `want_fd_creatures` blockers.
                  {k, _} =
                    Enum.find(req.items || [], fn {_k, val, _api, _pretty} ->
                      is_map(val) and map_size(val) == expected_count and
                        val |> Map.values() |> List.flatten() |> length() == 2
                    end)
                    |> case do
                      {found_k, _, _, _} -> {found_k, nil}
                      nil -> hd(Map.to_list(q["criteria"]))
                    end

                  probs =
                    Map.new(q["criteria"], fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)

                  %{"choice" => k, "probabilities" => probs}

                {"choice", :priority} ->
                  my_bf = Enum.filter(req.proj.battlefield, &(&1.controller_id == "seat1"))

                  has_guard? =
                    Enum.any?(
                      my_bf,
                      &(is_binary(&1.name) and String.starts_with?(&1.name, "Extra Guard"))
                    )

                  fd_count = Enum.count(my_bf, & &1.face_down?)
                  stack_empty? = req.proj.stack == []

                  cond do
                    req.proj.turn_number == 1 and stack_empty? and want_fd_creatures == 1 and
                      not has_guard? and
                        Enum.any?(q["criteria"], fn {_, d} ->
                          String.contains?(d, "Extra Guard")
                        end) ->
                      pick_matching.(q["criteria"], &String.contains?(&1, "Extra Guard"))

                    req.proj.turn_number == 1 and stack_empty? and fd_count < want_fd_creatures and
                        Enum.any?(q["criteria"], fn {_, d} ->
                          String.contains?(d, "Manifest Call")
                        end) ->
                      pick_matching.(q["criteria"], &String.contains?(&1, "Manifest Call"))

                    true ->
                      pick_matching.(q["criteria"], &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching.(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qkey, ans}
          end)

        {:ok, answers}
      end

      seat2_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qkey, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching.(q["criteria"], &String.contains?(&1, "Draw first"))

                {"choice", :attackers} ->
                  # Attack with all creatures (2 Swift Scouts)
                  {k, _} =
                    Enum.max_by(req.items || [], fn {_k, val, _api, _pretty} ->
                      if is_map(val), do: map_size(val), else: -1
                    end)
                    |> then(fn {found_k, _, _, _} -> {found_k, nil} end)

                  probs =
                    Map.new(q["criteria"], fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)

                  %{"choice" => k, "probabilities" => probs}

                {"choice", :priority} ->
                  my_creatures =
                    Enum.count(
                      req.proj.battlefield,
                      &(&1.controller_id == "seat2" and :creature in &1.types)
                    )

                  if req.proj.turn_number == 2 and req.proj.stack == [] and my_creatures < 2 and
                       Enum.any?(q["criteria"], fn {_, d} ->
                         String.contains?(d, "Swift Scout")
                       end) do
                    pick_matching.(q["criteria"], &String.contains?(&1, "Swift Scout"))
                  else
                    pick_matching.(q["criteria"], &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching.(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qkey, ans}
          end)

        {:ok, answers}
      end

      {:ok, recording, diag} =
        PremeAgents.record_with_diagnostics(single_fd_deck, atk_deck,
          seed: 4,
          max_turns: 3,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [local_scorer: seat1_scorer],
          seat2_client_opts: [local_scorer: seat2_scorer]
        )

      path = Path.join(dir, "fd-#{label}.json.gz")
      {:ok, _} = Replay.save!(recording, path)
      {:ok, r} = Replay.load(path)
      assert r.result.seat_stats["seat1"].fallbacks == 0
      assert r.result.seat_stats["seat2"].fallbacks == 0

      # Replay independently against raw engine events and verify exact raw blocker counts.
      successful = Enum.filter(diag.attempts, &(&1.step_after > &1.step_before))

      spec = %{
        turn_order: diag.turn_order,
        decks: diag.decks,
        seed: 4,
        player_names: Map.new(r.seats, fn {id, seat} -> {id, seat.display_name} end),
        predefined_tokens: CardStore.predefined_tokens(store)
      }

      {:awaiting_input, _, _, initial, _} = Engine.new_game(spec)

      {step_records, _} =
        Enum.map_reduce(successful, {initial, initial.turn_number}, fn att, {gs, cur_turn} ->
          {:ok, next, raw} =
            Attempt.run(gs, att.player_id, att.action,
              card_store: store,
              manland_exclude_oid: att.manland_exclude_oid
            )

          seq = att.step_after + 1
          p1 = Projection.filter_events(raw, gs, next, "seat1")
          p2 = Projection.filter_events(raw, gs, next, "seat2")
          {expected1, next_turn1} = extract_expected_tracked_with_turns(p1, raw, cur_turn)
          {expected2, _next_turn2} = extract_expected_tracked_with_turns(p2, raw, cur_turn)
          plays1 = ModelContext.count_recent_plays(p1)
          plays2 = ModelContext.count_recent_plays(p2)
          raw_blk = Enum.filter(raw, &match?(%Preme.Events.DeclareBlockers{}, &1))
          {{seq, raw_blk, p1, expected1, expected2, plays1, plays2}, {next, next_turn1}}
        end)

      # Verify the raw engine actually recorded our face-down block with nil projected blocker refs.
      raw_blk_events = Enum.flat_map(step_records, &elem(&1, 1))

      assert Enum.any?(raw_blk_events, fn ev ->
               ev.player_id == "seat1" and map_size(ev.blockers) == expected_count and
                 ev.blockers |> Map.values() |> List.flatten() |> length() == 2
             end),
             "#{label}: expected raw DeclareBlockers with #{expected_count} distinct blockers covering 2 attackers, got #{inspect(raw_blk_events)}"

      proj_blk_events =
        for {_, _, p1, _, _, _, _} <- step_records,
            ev <- p1,
            ev.type == :declare_blockers and ev.blockers != [],
            do: ev

      assert Enum.any?(proj_blk_events, fn ev ->
               length(ev.blockers) == 2 and
                 Enum.all?(
                   ev.blockers,
                   &match?(%{object_id: oid, name: nil} when is_integer(oid), &1.blocker)
                 ) and
                 ev.blockers |> Enum.map(& &1.blocker.object_id) |> Enum.uniq() |> length() ==
                   expected_count
             end)

      seat_steps_by_seq = %{
        "seat1" => Map.new(step_records, fn {seq, _, _, exp1, _, n1, _} -> {seq, {exp1, n1}} end),
        "seat2" => Map.new(step_records, fn {seq, _, _, _, exp2, _, n2} -> {seq, {exp2, n2}} end)
      }

      assert_every_new_tracked_event_seen(r.beats, seat_steps_by_seq)

      # Confirm the exact phrase appears in post-block observations for both seats.
      obs_text =
        for beat <- r.beats,
            d = beat.decision,
            d != nil,
            req <- d.prompt_requests,
            do: req.observation

      assert Enum.any?(obs_text, &String.contains?(&1, "seat1 blocked (#{expected_count})"))

      wrong_count = if expected_count == 1, do: 2, else: 1
      refute Enum.any?(obs_text, &String.contains?(&1, "seat1 blocked (#{wrong_count})"))
    end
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

    {step_records, {final, _turn}} =
      Enum.map_reduce(successful, {initial, initial.turn_number}, fn att, {gs, cur_turn} ->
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
        {expected1, next_turn1} = extract_expected_tracked_with_turns(p1, raw, cur_turn)
        {expected2, _next_turn2} = extract_expected_tracked_with_turns(p2, raw, cur_turn)
        plays1 = ModelContext.count_recent_plays(p1)
        plays2 = ModelContext.count_recent_plays(p2)
        {{seq, tracked1, expected1, expected2, plays1, plays2}, {next, next_turn1}}
      end)

    assert final.status == :finished

    logged =
      for beat <- r.beats,
          entry <- beat.event_log,
          entry.event.type in @tracked,
          do: {entry.seq, entry.event}

    assert logged == Enum.flat_map(step_records, &elem(&1, 1))

    seat_steps_by_seq = %{
      "seat1" => Map.new(step_records, fn {seq, _, exp1, _, n1, _} -> {seq, {exp1, n1}} end),
      "seat2" => Map.new(step_records, fn {seq, _, _, exp2, _, n2} -> {seq, {exp2, n2}} end)
    }

    assert_every_new_tracked_event_seen(r.beats, seat_steps_by_seq)
    r
  end

  defp extract_expected_tracked_with_turns(events, raw_events, init_turn) do
    raw_blockers = Enum.filter(raw_events, &match?(%Preme.Events.DeclareBlockers{}, &1))

    {rev, last_turn, []} =
      Enum.reduce(events, {[], init_turn, raw_blockers}, fn
        %{type: :turn_started, turn_number: t}, {acc, _cur, rb} ->
          {acc, t, rb}

        %{type: :declare_blockers, player_id: pid, blockers: blks},
        {acc, cur,
         [%Preme.Events.DeclareBlockers{player_id: raw_pid, blockers: raw_map} | rest_rb]}
        when raw_pid == pid ->
          if blks != [] do
            distinct = map_size(raw_map)
            assert distinct > 0
            {[{cur, "#{pid} blocked (#{distinct})"} | acc], cur, rest_rb}
          else
            assert map_size(raw_map) == 0
            {acc, cur, rest_rb}
          end

        %{type: type} = ev, {acc, cur, rb} when type in @tracked ->
          case expected_tracked_phrase(ev) do
            nil -> {acc, cur, rb}
            phrase -> {[{cur, phrase} | acc], cur, rb}
          end

        _ev, state ->
          state
      end)

    {Enum.reverse(rev), last_turn}
  end

  defp assert_every_new_tracked_event_seen(beats, seat_steps_by_seq) do
    init = %{"seat1" => {[], 0}, "seat2" => {[], 0}}

    Enum.reduce(beats, init, fn beat, pending ->
      pending =
        case beat.decision do
          %{player_id: pid, prompt_requests: [%{observation: obs} | _]} ->
            {expected, new_play_count} = Map.fetch!(pending, pid)

            if expected != [] do
              recent_entries = extract_recent_play_entries(obs)

              assert length(recent_entries) >= new_play_count,
                     "#{pid} at beat #{beat.index} only saw #{length(recent_entries)} plays, expected at least #{new_play_count}"

              new_slice = Enum.take(recent_entries, -new_play_count)
              assert_ordered_subsequence(expected, new_slice, pid, beat.index)
            end

            Map.put(pending, pid, {[], 0})

          _ ->
            pending
        end

      beat_seqs = beat.event_log |> Enum.map(& &1.seq) |> Enum.uniq()

      Enum.reduce(["seat1", "seat2"], pending, fn pid, acc ->
        {new_phrases, new_count} =
          Enum.reduce(beat_seqs, {[], 0}, fn seq, {phrases_acc, count_acc} ->
            {seq_phrases, seq_count} = Map.get(seat_steps_by_seq[pid], seq, {[], 0})
            {phrases_acc ++ seq_phrases, count_acc + seq_count}
          end)

        Map.update!(acc, pid, fn {exp, cnt} -> {exp ++ new_phrases, cnt + new_count} end)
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
        |> Enum.flat_map(&parse_recent_play_line/1)

      _ ->
        []
    end
  end

  defp parse_recent_play_line(line) do
    trimmed = String.trim(line)

    cond do
      String.starts_with?(trimmed, "(+") ->
        []

      match = Regex.run(~r/^T(\d+):\s*(.+)$/, trimmed) ->
        [_, turn_str, body] = match
        turn = String.to_integer(turn_str)
        body |> String.split("; ") |> Enum.map(&{turn, &1})

      true ->
        trimmed |> String.split("; ") |> Enum.map(&{nil, &1})
    end
  end

  defp assert_ordered_subsequence(expected, actual, pid, beat_index) do
    case match_subsequence(expected, actual) do
      :ok ->
        :ok

      {:missing, remaining} ->
        flunk(
          "#{pid} at beat #{beat_index} missed/reordered #{inspect(remaining)} in new RECENT PLAYS slice: #{inspect(actual)}"
        )
    end
  end

  defp match_subsequence([], _actual), do: :ok
  defp match_subsequence(remaining, []), do: {:missing, remaining}
  defp match_subsequence([h | t], [h | rest]), do: match_subsequence(t, rest)
  defp match_subsequence(expected, [_ | rest]), do: match_subsequence(expected, rest)

  defp expected_tracked_phrase(%{
         type: :declare_attackers,
         player_id: pid,
         attackers: [_ | _] = atks
       }),
       do: "#{pid} attacked (#{length(atks)})"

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
