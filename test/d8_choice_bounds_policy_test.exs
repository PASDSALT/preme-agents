defmodule PremeAgents.D8ChoiceBoundsPolicyTest do
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    CardStore,
    Engine,
    GameState,
    ManaCost,
    PaymentPlanner,
    Projection,
    TargetSpec
  }

  alias Preme.Deck.Pool
  alias Preme.Playtest.Reproducer
  alias PremeAgents.{DecisionClient, PaymentBounds, Recorder, Replay}
  alias PremeAgents.Decks.Deck

  defp card(name, opts) do
    mana_cost = Keyword.get(opts, :mana_cost)

    %CardDefinition{
      oracle_id: "d8-test-" <> String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-")),
      name: name,
      layout: Keyword.get(opts, :layout, "normal"),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, []),
      subtypes: Keyword.get(opts, :subtypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: mana_cost,
      mana_value:
        Keyword.get(opts, :mana_value, if(mana_cost, do: ManaCost.mana_value(mana_cost), else: 0)),
      power: Keyword.get(opts, :power),
      toughness: Keyword.get(opts, :toughness),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp basic_land(name, subtype),
    do: card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])

  defp synth_bolt do
    card("Synthetic Bolt",
      types: [:instant],
      mana_cost: %{R: 1},
      colors: [:red],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
          effect: {:deal_damage, {:slot, :t1}, 3}
        }
      ]
    )
  end

  defp synth_x_counter do
    card("Synthetic X Counter",
      types: [:instant],
      mana_cost: %{X: 1, U: 1},
      colors: [:blue],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          targets: [%TargetSpec{id: :t1, filter: :spell, count: 1}],
          effect:
            {:counter_unless_pays, {:controller_of, {:slot, :t1}}, [{:mana, %{X: 1}}],
             {:slot, :t1}}
        }
      ]
    )
  end

  defp exact_mv_blast do
    card("Exact MV Blast",
      types: [:sorcery],
      mana_cost: %{X: 1},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          targets: [
            %TargetSpec{
              id: :t1,
              filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
              count: 1
            }
          ],
          effect: {:destroy, {:slot, :t1}}
        }
      ]
    )
  end

  defp squad_creature do
    card("Synthetic Squad",
      types: [:creature],
      mana_cost: %{generic: 1, R: 1},
      colors: [:red],
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: :enters_battlefield,
          filter: :self,
          entry_copy_cost: {:squad, %{generic: 1}},
          effect: {:create_token, :self_copy, :controller, 1}
        }
      ]
    )
  end

  defp angel_fountain do
    card("Angel Fountain",
      types: [:artifact],
      mana_cost: %{W: 1},
      colors: [:white],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :W, 1, %{only_for: {:subtype, "Angel"}}},
          text: "{T}: Add {W}. Spend this mana only to cast an Angel spell."
        }
      ]
    )
  end

  defp optional_well do
    card("Optional Well",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:may, :controller, {:add_mana, :C, 1}},
          text: "{T}: You may add {C}."
        }
      ]
    )
  end

  defp x_gain_spell do
    card("X Gain",
      types: [:sorcery],
      mana_cost: %{X: 1},
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
      ]
    )
  end

  defp setup_x_counter(num_islands, extra_opts \\ []) do
    island = basic_land("Island", "Island")
    mountain = basic_land("Mountain", "Mountain")

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{
          "seat1" => %{
            hand:
              [%{label: :bolt, card_def: synth_bolt()}] ++
                Keyword.get(extra_opts, :seat1_extra_hand, []),
            battlefield: [%{card_def: mountain}] ++ Keyword.get(extra_opts, :seat1_extra_bf, []),
            library: Keyword.get(extra_opts, :seat1_library, [])
          },
          "seat2" => %{
            hand: [%{label: :counter, card_def: synth_x_counter()}],
            battlefield: List.duplicate(%{card_def: island}, num_islands)
          }
        },
        seed: 200 + num_islands
      })

    e2o = Projection.omniscient(st).entity_to_object
    bolt_oid = e2o[labels.bolt]
    counter_oid = e2o[labels.counter]

    {:awaiting_input, "seat1", %{id: p_tgt, kind: :choose_targets}, st1, _} =
      Engine.handle_action(st, "seat1", {:cast_spell, bolt_oid, %{using: :normal}})

    {:awaiting_input, "seat1", %{kind: :pay_mana}, st2, _} =
      Engine.handle_action(st1, "seat1", {:respond, p_tgt, [{:player, "seat2"}]})

    {:ok, st3, _} = PaymentPlanner.auto_pay(st2, "seat1", sources: :auto)
    {:ok, st4, _} = Engine.handle_action(st3, "seat1", :pass_priority)

    bolt_stack_oid = hd(st4.zones.stack)

    {:awaiting_input, "seat2", %{kind: :choose_x}, st5, _} =
      Engine.handle_action(st4, "seat2", {:cast_spell, counter_oid, %{using: :normal}})

    {st5, bolt_stack_oid}
  end

  defp commit_x_counter(state, prompt_id, bolt_stack_oid, x_val) do
    with {:awaiting_input, "seat2", %{id: tgt_id, kind: :choose_targets}, st_tgt, _} <-
           Engine.handle_action(state, "seat2", {:respond, prompt_id, x_val}),
         {:awaiting_input, "seat2", %{kind: :pay_mana}, st_pay, _} <-
           Engine.handle_action(st_tgt, "seat2", {:respond, tgt_id, [{:object, bolt_stack_oid}]}),
         {:ok, committed, _} <- PaymentPlanner.auto_pay(st_pay, "seat2", sources: :all_sources) do
      {:committed, length(committed.zones.stack)}
    end
  end

  defp contains_game_state?(%GameState{}), do: true
  defp contains_game_state?(%_{} = s), do: s |> Map.from_struct() |> contains_game_state?()

  defp contains_game_state?(m) when is_map(m),
    do: Enum.any?(m, fn {k, v} -> contains_game_state?(k) or contains_game_state?(v) end)

  defp contains_game_state?([]), do: false
  defp contains_game_state?([h | t]), do: contains_game_state?(h) or contains_game_state?(t)

  defp contains_game_state?(t) when is_tuple(t),
    do: t |> Tuple.to_list() |> contains_game_state?()

  defp contains_game_state?(_), do: false

  test "synthetic {X}{U} counterspell consumes P12 bounds across primary heuristic, scorer-failure fallback, and Recorder retry candidates" do
    heur_ctx = DecisionClient.new_ctx(backend: :heuristic)

    fail_ctx =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer: fn _req -> {:error, :simulated_failure} end
      )

    # 1. Two untapped Islands: X=0 and X=1 commit; X=2 fails payment.
    #    Policy choice (not engine-forced): heuristic preference 2 is disproven -> chooses verified 1!
    {st2, bolt2} = setup_x_counter(2)
    proj2 = Projection.for_player(st2, "seat2")
    pr2 = PaymentBounds.enrich_prompt(st2, "seat2", Projection.describe_prompt(st2, "seat2"))

    assert {:committed, 2} = commit_x_counter(st2, pr2.id, bolt2, 0)
    assert {:committed, 2} = commit_x_counter(st2, pr2.id, bolt2, 1)
    assert {:error, :insufficient_mana} = commit_x_counter(st2, pr2.id, bolt2, 2)

    policy = PremeAgents.Policy.new_ctx(backend: :heuristic)
    raw = Projection.describe_prompt(st2, "seat2")
    prepared = PremeAgents.Policy.prepare_prompt(st2, "seat2", raw, policy)
    assert prepared.disposition == :decide
    assert prepared.prompt == pr2
    assert {1, _} = PremeAgents.Policy.answer_prompt(proj2, prepared.prompt, [], policy)

    assert pr2.payment_bounds.reachable_values == [0, 1]
    assert pr2.payment_bounds.upper_bound == 1
    assert pr2.payment_bounds.upper_bound_proof == :payment_bound
    assert pr2.payment_bounds.exact_max == 1
    assert pr2.payment_bounds.exact_max? == true
    assert pr2.payment_bounds.proven_unique? == false
    assert PaymentBounds.forced_answer(pr2) == :none

    # Primary heuristic chooses verified 1 (policy choice with trace, not fallback)
    {h2, h2_trace, h2_ctx} = DecisionClient.answer_prompt(proj2, pr2, [], heur_ctx)
    assert h2 == 1
    assert h2_trace != nil
    assert h2_trace.fallback? == false
    assert h2_trace.headline == "X = 1"
    assert Enum.map(h2_trace.options, & &1.label) == ["X = 0", "X = 1"]
    assert h2_ctx.stats.fallbacks == 0
    assert {:committed, 2} = commit_x_counter(st2, pr2.id, bolt2, h2)

    # Scorer failure fallback ALSO chooses verified 1 (never disproven 2!)
    {f2, f2_trace, f2_ctx} = DecisionClient.answer_prompt(proj2, pr2, [], fail_ctx)
    assert f2 == 1
    assert f2_trace.fallback? == true
    assert f2_trace.fallback_reason =~ "simulated_failure"
    assert f2_ctx.stats.fallbacks == 1
    assert {:committed, 2} = commit_x_counter(st2, pr2.id, bolt2, f2)

    # Recorder retry candidates after rejected -1 rank [1, 0, :cancel] and NEVER include disproven 2!
    cands2 = DecisionClient.fallback_prompt_candidates(proj2, pr2, -1)
    assert Enum.map(cands2, &elem(&1, 0)) == [1, 0, :cancel]

    # 2. One untapped Island: ONLY X=0 commits -> engine-forced unique answer (trace == nil)!
    {st1, bolt1} = setup_x_counter(1)
    proj1 = Projection.for_player(st1, "seat2")
    pr1 = PaymentBounds.enrich_prompt(st1, "seat2", Projection.describe_prompt(st1, "seat2"))

    assert {:committed, 2} = commit_x_counter(st1, pr1.id, bolt1, 0)
    assert {:error, :insufficient_mana} = commit_x_counter(st1, pr1.id, bolt1, 1)

    assert pr1.payment_bounds.reachable_values == [0]
    assert pr1.payment_bounds.proven_unique? == true
    assert pr1.payment_bounds.unique_value == 0
    assert PaymentBounds.forced_answer(pr1) == {:ok, 0}

    assert {0, nil, %{stats: %{fallbacks: 0}}} =
             DecisionClient.answer_prompt(proj1, pr1, [], heur_ctx)

    assert {0, nil, %{stats: %{fallbacks: 0}}} =
             DecisionClient.answer_prompt(proj1, pr1, [], fail_ctx)

    # 3. Zero mana: proven impossible -> engine-forced legal :cancel on cancellable prompt!
    {st0, bolt0} = setup_x_counter(0)
    proj0 = Projection.for_player(st0, "seat2")
    pr0 = PaymentBounds.enrich_prompt(st0, "seat2", Projection.describe_prompt(st0, "seat2"))

    assert {:error, :insufficient_mana} = commit_x_counter(st0, pr0.id, bolt0, 0)
    assert pr0.payment_bounds.reachable_values == []
    assert pr0.payment_bounds.proven_impossible? == true
    assert PaymentBounds.forced_answer(pr0) == {:ok, :cancel}

    assert {:cancel, nil, %{stats: %{fallbacks: 0}}} =
             DecisionClient.answer_prompt(proj0, pr0, [], heur_ctx)

    assert {:cancel, nil, %{stats: %{fallbacks: 0}}} =
             DecisionClient.answer_prompt(proj0, pr0, [], fail_ctx)

    # Non-cancellable proven-impossible prompt records distinct fallback instead of crashing
    pr0_nc = Map.put(pr0, :cancellable?, false)
    {nc_ans, nc_trace, nc_ctx} = DecisionClient.answer_prompt(proj0, pr0_nc, [], heur_ctx)
    assert is_integer(nc_ans)
    assert nc_trace.fallback? == true
    assert nc_trace.fallback_reason =~ "proven_impossible_non_cancellable_fallback"
    assert nc_ctx.stats.fallbacks == 1

    # 4. Three untapped Islands (enough for X=2): preserves legal heuristic preference 2!
    {st3, bolt3} = setup_x_counter(3)
    proj3 = Projection.for_player(st3, "seat2")
    pr3 = PaymentBounds.enrich_prompt(st3, "seat2", Projection.describe_prompt(st3, "seat2"))

    assert pr3.payment_bounds.reachable_values == [0, 1, 2]
    assert pr3.payment_bounds.exact_max == 2
    assert pr3.payment_bounds.proven_unique? == false

    {h3, h3_trace, h3_ctx} = DecisionClient.answer_prompt(proj3, pr3, [], heur_ctx)
    assert h3 == 2
    assert h3_trace.fallback? == false
    assert h3_trace.headline == "X = 2"
    assert h3_ctx.stats.fallbacks == 0
    assert {:committed, 2} = commit_x_counter(st3, pr3.id, bolt3, h3)

    {f3, f3_trace, _} = DecisionClient.answer_prompt(proj3, pr3, [], fail_ctx)
    assert f3 == 2
    assert f3_trace.fallback? == true
  end

  test "heuristic tie rule prefers higher verified value on equidistant alternatives and prefers verified over unverified" do
    pid = "seat1"
    mv1 = card("One Drop", types: [:creature], mana_cost: %{generic: 1}, power: 1, toughness: 1)
    mv3 = card("Three Drop", types: [:creature], mana_cost: %{generic: 3}, power: 3, toughness: 3)
    mountain = basic_land("Mountain", "Mountain")

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :spell, card_def: exact_mv_blast()}],
            battlefield: List.duplicate(%{card_def: mountain}, 3)
          },
          "seat2" => %{battlefield: [%{card_def: mv1}, %{card_def: mv3}]}
        },
        seed: 210
      })

    oid = Projection.omniscient(st).entity_to_object[labels.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, ch_st, _} =
      Engine.handle_action(st, pid, {:cast_spell, oid, %{using: :normal}})

    proj = Projection.for_player(ch_st, pid)
    enriched = PaymentBounds.enrich_prompt(ch_st, pid, Projection.describe_prompt(ch_st, pid))

    assert enriched.payment_bounds.reachable_values == [1, 3]
    assert enriched.payment_bounds.verdicts[2] == :unreachable

    # Preference 2 is equidistant from 1 and 3 -> tie rule picks higher verified value (3)
    heur_ctx = DecisionClient.new_ctx(backend: :heuristic)
    {ans, trace, _} = DecisionClient.answer_prompt(proj, enriched, [], heur_ctx)
    assert ans == 3
    assert trace.fallback? == false
    assert trace.headline == "X = 3"

    # Optional Well + X Gain: preference 2 is {:unknown, :set_aside_sources}, verified [0] wins over unverified [1]
    {:ok, well_st, well_labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :spell, card_def: x_gain_spell()}],
            battlefield: [%{card_def: optional_well()}]
          },
          "seat2" => %{}
        },
        seed: 211
      })

    well_oid = Projection.omniscient(well_st).entity_to_object[well_labels.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, ch_well, _} =
      Engine.handle_action(well_st, pid, {:cast_spell, well_oid, %{using: :normal}})

    well_proj = Projection.for_player(ch_well, pid)
    well_pr = PaymentBounds.enrich_prompt(ch_well, pid, Projection.describe_prompt(ch_well, pid))

    {w_ans, w_trace, _} = DecisionClient.answer_prompt(well_proj, well_pr, [], heur_ctx)
    assert w_ans == 0
    assert w_trace.fallback? == false
    assert Enum.map(w_trace.options, & &1.label) == ["X = 0", "X = 1 (unverified)"]
  end

  test "budget exhaustion, nonzero lower bounds, and stale prompts stay sound across backends" do
    pid = "seat1"
    mountain = basic_land("Mountain", "Mountain")
    heur_ctx = DecisionClient.new_ctx(backend: :heuristic)

    local_ctx =
      DecisionClient.new_ctx(backend: :local, local_scorer: fn _ -> {:error, :unused} end)

    # 1. Budget exhaustion:
    # (a) budget: 1 on X Gain with 4 Mountains -> [0] with budget_exhausted?: true -> incomplete singleton fallback
    {:ok, st_b, labels_b} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :spell, card_def: x_gain_spell()}],
            battlefield: List.duplicate(%{card_def: mountain}, 4)
          },
          "seat2" => %{}
        },
        seed: 220
      })

    oid_b = Projection.omniscient(st_b).entity_to_object[labels_b.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, ch_b, _} =
      Engine.handle_action(st_b, pid, {:cast_spell, oid_b, %{using: :normal}})

    proj_b = Projection.for_player(ch_b, pid)
    raw_b = Projection.describe_prompt(ch_b, pid)
    budget_pr = PaymentBounds.enrich_prompt(ch_b, pid, raw_b, budget: 1)
    bb = budget_pr.payment_bounds

    assert bb.budget_exhausted? == true
    assert bb.complete? == false
    assert bb.proven_unique? == false
    assert bb.proven_impossible? == false
    assert bb.expanded? == false
    assert bb.reachable_values == [0]

    for ctx <- [heur_ctx, local_ctx] do
      {ans, trace, ctx2} = DecisionClient.answer_prompt(proj_b, budget_pr, [], ctx)
      assert ans == 0
      assert trace != nil
      assert trace.fallback? == true
      assert trace.fallback_reason =~ "limited_search_incomplete_singleton"
      assert trace.fallback_reason =~ "budget exhausted"
      assert ctx2.stats.fallbacks == 1
    end

    # (b) budget: 2 on X Gain -> [0, 1] with budget_exhausted?: true -> model instructions note exhaustion and never claim exact max
    budget2_pr = PaymentBounds.enrich_prompt(ch_b, pid, raw_b, budget: 2)
    assert budget2_pr.payment_bounds.budget_exhausted? == true
    assert budget2_pr.payment_bounds.reachable_values == [0, 1]
    assert budget2_pr.payment_bounds.exact_max? == false

    parent = self()

    budget_scorer = fn req ->
      send(parent, {:budget_req, req})
      %{"x_val" => q} = req.questions
      keys = q["criteria"] |> Map.keys() |> Enum.sort()
      pick = hd(keys)

      {:ok,
       %{
         "x_val" => %{"probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}
       }}
    end

    {_, _, _} =
      DecisionClient.answer_prompt(
        proj_b,
        budget2_pr,
        [],
        DecisionClient.new_ctx(backend: :local, local_scorer: budget_scorer)
      )

    assert_receive {:budget_req, budget_req}
    assert budget_req.questions["x_val"]["instructions"] =~ "Search budget exhausted"
    refute budget_req.questions["x_val"]["instructions"] =~ "Exact maximum"

    # 2. Nonzero lower bound (prompt.options[:min] = 3 on engine prompt) + subwindow min: 5
    ch_min3 =
      put_in(ch_b.pending_prompt.options, Map.put(ch_b.pending_prompt.options || %{}, :min, 3))

    proj_min3 = Projection.for_player(ch_min3, pid)
    raw_min3 = Projection.describe_prompt(ch_min3, pid)
    pr_min3 = PaymentBounds.enrich_prompt(ch_min3, pid, raw_min3)

    assert pr_min3.payment_bounds.prompt_min == 3
    assert pr_min3.payment_bounds.window_min == 3
    assert pr_min3.payment_bounds.reachable_values == [3, 4]
    assert pr_min3.payment_bounds.exact_max == 4
    assert pr_min3.payment_bounds.exact_max? == true
    assert pr_min3.payment_bounds.unexamined_below? == false
    assert pr_min3.payment_bounds.complete? == true

    # Heuristic prefers 3 (raw heuristic min(max(3, 2), 6) == 3), which is verified reachable!
    {m3_ans, m3_trace, _} = DecisionClient.answer_prompt(proj_min3, pr_min3, [], heur_ctx)
    assert m3_ans == 3
    assert m3_trace.fallback? == false

    # Subwindow min: 4 leaves 3 unexamined_below? -> NOT proven_unique even though only [4] in 4..16!
    pr_sub = PaymentBounds.enrich_prompt(ch_min3, pid, raw_min3, min: 4)
    assert pr_sub.payment_bounds.reachable_values == [4]
    assert pr_sub.payment_bounds.unexamined_below? == true
    assert pr_sub.payment_bounds.proven_unique? == false
    assert pr_sub.payment_bounds.complete? == false

    {sub_ans, sub_trace, _} = DecisionClient.answer_prompt(proj_min3, pr_sub, [], heur_ctx)
    assert sub_ans == 4
    assert sub_trace.fallback? == true
    assert sub_trace.fallback_reason =~ "unexamined values remain below 4"

    # 3. Stale prompt (mismatched prompt.id) and no pending prompt
    stale_raw = %{raw_b | id: raw_b.id + 99}
    stale_pr = PaymentBounds.enrich_prompt(ch_b, pid, stale_raw)
    assert stale_pr.payment_bounds.error == :prompt_id_mismatch
    assert stale_pr.payment_bounds.proven_unique? == false
    assert stale_pr.payment_bounds.proven_impossible? == false
    assert stale_pr.payment_bounds.complete? == false

    for ctx <- [heur_ctx, local_ctx] do
      {s_ans, s_trace, s_ctx} = DecisionClient.answer_prompt(proj_b, stale_pr, [], ctx)
      assert s_ans == :cancel
      assert s_trace.fallback? == true
      assert s_trace.fallback_reason =~ "choice_bounds_error_cancel"
      assert s_trace.fallback_reason =~ "prompt_id_mismatch"
      assert s_ctx.stats.fallbacks == 1
    end

    no_prompt_bounds = PaymentBounds.choose_x_bounds(st_b, pid, raw_b)
    assert no_prompt_bounds.error == :no_pending_prompt
    assert no_prompt_bounds.proven_impossible? == false
  end

  test "choice bounds and decisions are invariant under hidden-state swaps and leak no GameState" do
    hidden_a =
      card("Secret Alpha", types: [:creature], mana_cost: %{G: 2}, power: 2, toughness: 2)

    hidden_b = card("Secret Beta", types: [:creature], mana_cost: %{W: 3}, power: 3, toughness: 3)
    lib_a = card("Deep Card A", types: [:sorcery], mana_cost: %{R: 4})
    lib_b = card("Deep Card B", types: [:sorcery], mana_cost: %{B: 5})

    {st_a, _} =
      setup_x_counter(2,
        seat1_extra_hand: [%{card_def: hidden_a}],
        seat1_extra_bf: [%{label: :morph, card_def: hidden_a}],
        seat1_library: [%{card_def: lib_a}]
      )

    {st_b, _} =
      setup_x_counter(2,
        seat1_extra_hand: [%{card_def: hidden_b}],
        seat1_extra_bf: [%{label: :morph, card_def: hidden_b}],
        seat1_library: [%{card_def: lib_b}]
      )

    flip_down = fn st, name ->
      oid =
        Enum.find(st.zones.battlefield, fn id ->
          st.objects[id].base.name == name
        end)

      put_in(st.objects[oid].face_down?, true)
    end

    st_a = flip_down.(st_a, "Secret Alpha")
    st_b = flip_down.(st_b, "Secret Beta")

    pr_a = PaymentBounds.enrich_prompt(st_a, "seat2", Projection.describe_prompt(st_a, "seat2"))
    pr_b = PaymentBounds.enrich_prompt(st_b, "seat2", Projection.describe_prompt(st_b, "seat2"))

    refute contains_game_state?(pr_a)
    assert pr_a.payment_bounds == pr_b.payment_bounds

    proj_a = Projection.for_player(st_a, "seat2")
    proj_b = Projection.for_player(st_b, "seat2")
    assert proj_a == proj_b

    heur_ctx = DecisionClient.new_ctx(backend: :heuristic)
    {ha, ta, _} = DecisionClient.answer_prompt(proj_a, pr_a, [], heur_ctx)
    {hb, tb, _} = DecisionClient.answer_prompt(proj_b, pr_b, [], heur_ctx)
    assert ha == hb and ha == 1
    assert Map.drop(ta, [:latency_ms]) == Map.drop(tb, [:latency_ms])

    parent = self()

    scorer = fn req ->
      send(parent, {:req, req})
      %{"x_val" => q} = req.questions
      keys = q["criteria"] |> Map.keys() |> Enum.sort()
      pick = Enum.find(keys, &(q["criteria"][&1] == "X = 1")) || hd(keys)

      {:ok,
       %{
         "x_val" => %{"probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}
       }}
    end

    ctx_l = DecisionClient.new_ctx(backend: :local, seed: 42, local_scorer: scorer)
    {la, _, _} = DecisionClient.answer_prompt(proj_a, pr_a, [], ctx_l)
    assert_receive {:req, req_a}
    {lb, _, _} = DecisionClient.answer_prompt(proj_b, pr_b, [], ctx_l)
    assert_receive {:req, req_b}

    refute contains_game_state?(req_a)
    assert la == lb and la == 1
    assert req_a.observation == req_b.observation
    assert req_a.questions == req_b.questions
  end

  test "heuristic :choose_squad consumes P12 bounds when projection overestimates restricted mana" do
    pid = "seat1"
    mountain = basic_land("Mountain", "Mountain")

    # 3 Mountains + 2 Angel Fountains: projection sees 5 sources (base 2 -> spare 3 -> raw heuristic wants squad 3),
    # but Angel Fountain mana cannot pay for non-Angel Synthetic Squad, so only squad [0, 1] are reachable!
    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :sq, card_def: squad_creature()}],
            battlefield: [
              %{card_def: mountain},
              %{card_def: mountain},
              %{card_def: mountain},
              %{card_def: angel_fountain()},
              %{card_def: angel_fountain()}
            ]
          },
          "seat2" => %{}
        },
        seed: 230
      })

    sq_oid = Projection.omniscient(st).entity_to_object[labels.sq]

    {:awaiting_input, ^pid, %{kind: :choose_squad}, ch_sq, _} =
      Engine.handle_action(st, pid, {:cast_spell, sq_oid, %{using: :normal}})

    proj = Projection.for_player(ch_sq, pid)
    pr = PaymentBounds.enrich_prompt(ch_sq, pid, Projection.describe_prompt(ch_sq, pid))

    assert pr.payment_bounds.reachable_values == [0, 1]
    assert pr.payment_bounds.verdicts[3] == :unreachable

    heur_ctx = DecisionClient.new_ctx(backend: :heuristic)
    {ans, trace, _} = DecisionClient.answer_prompt(proj, pr, [], heur_ctx)
    assert ans == 1
    assert trace.fallback? == false
    assert trace.headline == "Squad = 1 (+1 copy)"

    # Verify it actually commits through payment!
    {:awaiting_input, ^pid, %{kind: :pay_mana}, pay_st, _} =
      Engine.handle_action(ch_sq, pid, {:respond, pr.id, ans})

    assert {:ok, paid, _} = PaymentPlanner.auto_pay(pay_st, pid, sources: :all_sources)
    assert length(paid.zones.stack) == 1
  end

  @tag :tmp_dir
  test "live Recorder heuristic {X}{U} counterspell commits cleanly with zero pay_mana rollbacks, bounded retry recovery, and clean Replay + Reproducer round-trip",
       %{tmp_dir: dir} do
    island = basic_land("Island", "Island")
    mountain = basic_land("Mountain", "Mountain")
    xcounter = synth_x_counter()

    free_spells =
      for i <- 1..8 do
        card("Synthetic Ritual #{i}",
          types: [:sorcery],
          mana_cost: %{},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )
      end

    fillers =
      for i <- 1..8 do
        card("Heavy Relic #{i}", types: [:enchantment], mana_cost: %{generic: 9, U: 1})
      end

    store = CardStore.new([island, mountain, xcounter | free_spells ++ fillers])
    pool = Pool.from_supported(store)

    deck_caster = %Deck{
      id: "d8-live-caster",
      name: "D8 Live Caster",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [%{card: mountain.name, count: 28}] ++
          Enum.map(free_spells, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    deck_counter = %Deck{
      id: "d8-live-counter",
      name: "D8 Live Counter",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [%{card: island.name, count: 24}, %{card: xcounter.name, count: 4}] ++
          Enum.map(fillers, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    # Find a seed where seat2 casts Synthetic X Counter on turn 2 (1 or 2 Islands)
    {seed, replay, diag} =
      Enum.find_value(1..40, fn s ->
        {:ok, r, d} =
          Recorder.record_with_diagnostics(deck_caster, deck_counter,
            seed: s,
            max_turns: 4,
            card_store: store,
            pool: pool,
            seat1_backend: :heuristic,
            seat2_backend: :heuristic
          )

        x_atts = Enum.filter(d.attempts, &(&1.prompt_kind == :choose_x))
        if x_atts != [], do: {s, r, d}, else: nil
      end)

    # Zero substitutions, zero cancelled attempts, zero rolled-back decisions!
    assert replay.result.substitutions == 0
    assert diag.findings == []
    refute Enum.any?(diag.attempts, &match?({:cancelled, _}, &1.outcome))
    refute Enum.any?(replay.beats, &(&1.decision && &1.decision[:rolled_back_by] != nil))

    # Replay round-trip + Reproducer v4 verification
    path = Path.join(dir, "d8_counter.json.gz")
    assert {:ok, _} = Replay.save!(replay, path)
    assert {:ok, loaded} = Replay.load(path)
    assert Map.delete(loaded, :file_size_bytes) == replay

    etf =
      Reproducer.save_bundle(dir, diag.decks, diag, %{
        card_store_digest: diag.card_store_digest,
        discovery_source: :game_first
      })

    assert {:clean, _steps} = Reproducer.verify_bundle(etf, store)

    # Also test Recorder retry on a policy :choose_x beat (where >= 2 options exist):
    # Find a seed with a policy :choose_x decision beat, override its answer to -1,
    # and prove Recorder retries a verified reachable alternative that commits with zero rollback!
    policy_seed =
      Enum.find(1..40, fn s ->
        {:ok, r, _d} =
          Recorder.record_with_diagnostics(deck_caster, deck_counter,
            seed: s,
            max_turns: 5,
            card_store: store,
            pool: pool,
            seat1_backend: :heuristic,
            seat2_backend: :heuristic
          )

        Enum.any?(r.beats, &(&1.decision && &1.decision.kind == :choose_x))
      end)

    assert is_integer(policy_seed)

    {:ok, retry_replay, retry_diag} =
      Recorder.record_with_diagnostics(deck_caster, deck_counter,
        seed: policy_seed,
        max_turns: 5,
        card_store: store,
        pool: pool,
        seat1_backend: :heuristic,
        seat2_backend: :heuristic,
        decision_override: fn
          :prompt, "seat2", %{kind: :choose_x}, _proposed -> -1
          _kind, _pid, _ctx, proposed -> proposed
        end
      )

    x_retry_beats =
      for b <- retry_replay.beats,
          d = b.decision,
          is_map(d),
          d.kind == :choose_x,
          do: d

    assert x_retry_beats != []

    for d <- x_retry_beats do
      assert d.substituted? == true
      assert match?({:respond, _, -1}, d.attempted_action)
      assert {:respond, _, applied_x} = d.applied_action
      assert is_integer(applied_x) and applied_x >= 0
      assert d.recovery.path == :prompt_fallback
      assert d.recovery.reason == :invalid_x_value
      assert d.recovery.applied_source == :heuristic
      # Recovered verified X commits cleanly without rolling back at pay_mana!
      assert d[:rolled_back_by] == nil
    end

    refute Enum.any?(retry_diag.attempts, &match?({:cancelled, _}, &1.outcome))

    retry_etf =
      Reproducer.save_bundle(dir, retry_diag.decks, retry_diag, %{
        card_store_digest: retry_diag.card_store_digest,
        discovery_source: :game_first
      })

    assert {:clean, _steps} = Reproducer.verify_bundle(retry_etf, store)
    _ = seed
  end

  test "live Recorder heuristic backend cancels 30-only empty partial window once without looping or submitting disproven values" do
    free_alt = %{id: {:line, 1}, line: 1, kind: :alternative_cost, cost: [{:mana, %{}}]}
    mountain = basic_land("Mountain", "Mountain")

    batteries =
      for i <- 1..3 do
        card("Giant Battery #{i}",
          types: [:artifact],
          mana_cost: %{},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [:tap],
              effect: {:add_mana, :C, 30},
              text: "{T}: Add 30 {C}."
            }
          ]
        )
      end

    mv30_targets =
      for i <- 1..3 do
        card("Free Thirty Target #{i}",
          types: [:creature],
          mana_cost: %{generic: 30},
          power: 1,
          toughness: 1,
          abilities: [free_alt]
        )
      end

    blasts =
      for i <- 1..3 do
        %{exact_mv_blast() | oracle_id: "d8-30-blast-#{i}", name: "Exact MV Blast #{i}"}
      end

    store = CardStore.new([mountain | batteries ++ mv30_targets ++ blasts])
    pool = Pool.from_supported(store)

    deck = %Deck{
      id: "d8-heur-30-only",
      name: "D8 Heuristic 30-Only",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [%{card: mountain.name, count: 24}] ++
          Enum.map(batteries ++ mv30_targets ++ blasts, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    {replay, diag, x_beat} =
      Enum.find_value(1..40, fn s ->
        {:ok, r, d} =
          Recorder.record_with_diagnostics(deck, deck,
            seed: s,
            max_turns: 4,
            card_store: store,
            pool: pool,
            seat1_backend: :heuristic,
            seat2_backend: :heuristic
          )

        beat = Enum.find(r.beats, &(&1.decision && &1.decision.kind == :choose_x))
        if beat != nil, do: {r, d, beat}, else: nil
      end)

    assert x_beat.decision.fallback? == true
    assert x_beat.decision.fallback_reason =~ "limited_search_empty_menu_cancel"
    assert match?({:respond, _, :cancel}, x_beat.decision.attempted_action)
    assert match?({:respond, _, :cancel}, x_beat.decision.applied_action)
    assert is_integer(x_beat.decision[:rolled_back_by])
    assert replay.result.ended_reason != "step limit (3000)"

    refute Enum.any?(
             diag.attempts,
             &(&1.prompt_kind == :choose_x and
                 (match?({:respond, _, 0}, &1.action) or match?({:respond, _, 2}, &1.action)))
           )
  end
end
