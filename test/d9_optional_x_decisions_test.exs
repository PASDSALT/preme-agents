defmodule PremeAgents.D9OptionalXDecisionsTest do
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    CardStore,
    Engine,
    GameState,
    ManaCost,
    Projection
  }

  alias Preme.Deck.Pool
  alias Preme.Effects.VM
  alias Preme.Playtest.{Reproducer, Runner, Session}

  alias PremeAgents.{
    Decision,
    DecisionClient,
    PaymentBounds,
    Policy,
    Recorder,
    Replay,
    SmartPass
  }

  alias PremeAgents.Decks.Deck

  # --- Synthetic Fixtures ---

  defp card(name, opts) do
    mana_cost = Keyword.get(opts, :mana_cost, %{})

    %CardDefinition{
      oracle_id: "d9-test-" <> String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-")),
      name: name,
      layout: "normal",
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
      faces: [],
      supported?: true
    }
  end

  defp basic_land(name, subtype),
    do: card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])

  defp synthetic_tomb(idx \\ 1) do
    name = if idx == 1, do: "Synthetic Tomb", else: "Synthetic Tomb #{idx}"

    card(name,
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 2}, {:deal_damage, :controller, 2}]},
          text: "{T}: Add {C}{C}. #{name} deals 2 damage to you."
        }
      ]
    )
  end

  defp mana_rock do
    card("Synthetic Sol",
      types: [:artifact],
      mana_cost: %{generic: 1},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :C, 2},
          text: "{T}: Add {C}{C}."
        }
      ]
    )
  end

  defp optional_well(idx \\ 1) do
    name = if idx == 1, do: "Optional Well", else: "Optional Well #{idx}"

    card(name,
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

  defp optional_x_spell(name, cost_terms) do
    card(name,
      types: [:sorcery],
      mana_cost: %{},
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect:
            {:may_pay_cost, :controller, cost_terms,
             %{
               if_paid: {:change_life, :gain, :controller, :x},
               if_not_paid: {:change_life, :lose, :controller, 5}
             }},
          text: "You may pay optional X. If you do, gain X life. Otherwise lose 5 life."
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

  defp setup_optional_prompt(battlefield_cards, cost_terms, extra_opts \\ []) do
    pid = Keyword.get(extra_opts, :player_id, "seat1")
    life = Keyword.get(extra_opts, :life, 20)

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          "seat1" => %{
            name: "Seat 1",
            life: if(pid == "seat1", do: life, else: 20),
            battlefield: if(pid == "seat1", do: battlefield_cards, else: [])
          },
          "seat2" => %{
            name: "Seat 2",
            life: if(pid == "seat2", do: life, else: 20),
            battlefield: if(pid == "seat2", do: battlefield_cards, else: [])
          }
        },
        seed: Keyword.get(extra_opts, :seed, 901)
      })

    {:awaiting_input, ^pid, _prompt, opt_st, _} =
      VM.run(
        st,
        {:may_pay_cost, :controller, cost_terms,
         %{
           if_paid: {:change_life, :gain, :controller, :x},
           if_not_paid: {:change_life, :lose, :controller, 5}
         }},
        %{controller_id: pid, source_object_id: nil}
      )

    {opt_st, labels, Projection.omniscient(st).entity_to_object}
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

  defp label_scorer(parent, pattern) do
    fn req ->
      send(parent, {:local_req, req})

      answers =
        Map.new(req.questions, fn {qk, q} ->
          case q["type"] do
            "choice" ->
              crit = q["criteria"]
              keys = crit |> Map.keys() |> Enum.sort()
              pick = Enum.find(keys, &(crit[&1] =~ pattern)) || hd(keys)

              {qk,
               %{
                 "choice" => pick,
                 "probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})
               }}

            "noul" ->
              {qk, %{"noul" => 0.9}}

            "score" ->
              {qk, %{"score" => 3.0}}
          end
        end)

      {:ok, answers}
    end
  end

  defp deck_fixture(land_cards, spell_card, deck_id) do
    fillers =
      for i <- 1..8 do
        card("Heavy Relic #{i}", types: [:artifact], mana_cost: %{generic: 9})
      end

    store = CardStore.new(land_cards ++ [spell_card | fillers])
    pool = Pool.from_supported(store)

    deck = %Deck{
      id: deck_id,
      name: deck_id,
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        Enum.map(land_cards, &%{card: &1.name, count: 4}) ++
          [%{card: spell_card.name, count: 4}] ++
          Enum.map(fillers, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    {store, pool, deck}
  end

  defp game_local_scorer(land_prefix, spell_name, opt_x_pattern) do
    fn req ->
      answers =
        Map.new(req.questions, fn {qk, q} ->
          case q["type"] do
            "choice" ->
              crit = q["criteria"]
              keys = crit |> Map.keys() |> Enum.sort()

              has_land? =
                Enum.any?(req.proj.battlefield, &String.starts_with?(&1.name, land_prefix))

              pick =
                cond do
                  req.kind == :pay_optional_cost ->
                    Enum.find(keys, &(crit[&1] =~ opt_x_pattern)) || hd(keys)

                  req.kind == :priority ->
                    Enum.find(keys, &(crit[&1] =~ land_prefix)) ||
                      if(has_land?,
                        do: Enum.find(keys, &(crit[&1] =~ spell_name)),
                        else: nil
                      ) ||
                      Enum.find(keys, &(crit[&1] =~ "Pass priority")) ||
                      hd(keys)

                  true ->
                    Enum.find(keys, &(crit[&1] =~ ~r/Keep|Play first/i)) || hd(keys)
                end

              {qk,
               %{
                 "choice" => pick,
                 "probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})
               }}

            "noul" ->
              {qk, %{"noul" => 1.0}}

            "score" ->
              {qk, %{"score" => 3.0}}
          end
        end)

      {:ok, answers}
    end
  end

  defp game_numbered_selector(land_prefix, spell_name, opt_x_pattern, parent) do
    Decision.scorer(fn menu ->
      if parent, do: send(parent, {:selector_menu, menu})
      has_land? = Enum.any?(menu.view.battlefield, &String.starts_with?(&1.name, land_prefix))

      idx =
        cond do
          menu.kind == :pay_optional_cost ->
            Enum.find_index(menu.labels, &(&1 =~ opt_x_pattern))

          menu.kind == :priority ->
            Enum.find_index(menu.labels, &(&1 =~ land_prefix)) ||
              if(has_land?, do: Enum.find_index(menu.labels, &(&1 =~ spell_name)), else: nil) ||
              Enum.find_index(menu.labels, &(&1 =~ "Pass priority"))

          true ->
            Enum.find_index(menu.labels, &(&1 =~ ~r/Keep|Play first/i))
        end

      (idx || 0) + 1
    end)
  end

  defp find_seat_optional_seed(deck1, deck2, store, pool, target_seat, seat1_opts, seat2_opts) do
    Enum.find(1..40, fn seed ->
      {:ok, _r, d} =
        Recorder.record_with_diagnostics(deck1, deck2,
          seed: seed,
          max_turns: 3,
          card_store: store,
          pool: pool,
          seat1_backend: Keyword.get(seat1_opts, :backend, :local),
          seat1_client_opts: Keyword.delete(seat1_opts, :backend),
          seat2_backend: Keyword.get(seat2_opts, :backend, :local),
          seat2_client_opts: Keyword.delete(seat2_opts, :backend)
        )

      Enum.any?(
        d.attempts,
        &(&1.player_id == target_seat and &1.prompt_kind == :pay_optional_cost)
      )
    end)
  end

  # --- 1. Descriptor separation, zero vs decline, fixed components at zero ---

  test "reads projected optional_amount descriptor, keeps announcement and fixed optional costs distinct, and checks fixed components at zero" do
    # A. {X} on Synthetic Tomb: choice_spec is {:optional_amount, _}; X=0 is payable under :auto,
    # while X=1, 2 are manual_only (:all_sources only).
    {opt_x, labels_x, e2o_x} =
      setup_optional_prompt([%{label: :tomb, card_def: synthetic_tomb()}], [{:mana, %{X: 1}}])

    tomb_oid = e2o_x[labels_x.tomb]
    desc_x = Projection.describe_prompt(opt_x, "seat1")
    assert {:optional_amount, spec_x} = desc_x.choice_spec
    assert spec_x.min == 0
    assert spec_x.zero_distinct_from_decline? == true
    assert spec_x.attempt_action == :auto_pay_optional_x
    assert PaymentBounds.optional_x_prompt?(desc_x) == true
    assert SmartPass.forced_prompt_answer(desc_x) == :none
    assert SmartPass.strategic_shortcut_answer(desc_x) == :none

    prep_x = PaymentBounds.prepare_prompt(opt_x, "seat1", desc_x)
    assert prep_x.disposition == :decide
    assert prep_x.forced_answer == :none
    refute contains_game_state?(prep_x)

    bx = prep_x.prompt.payment_bounds
    assert bx.kind == :pay_optional_x
    assert bx.zero_allowed? == true
    assert bx.zero_auto_verdict == :ok
    assert bx.zero_all_verdict == :ok
    assert bx.auto_reachable_values == [0]
    assert bx.all_reachable_values == [0, 1, 2]
    assert bx.manual_only_values == [1, 2]
    assert bx.policy_excluded_values == [1, 2]
    assert bx.definitely_unpayable? == false

    # B. {X}{C} on Synthetic Tomb: fixed {C} component checked at X=0 ->
    # :auto fails at X=0, :all_sources succeeds at X=0 and X=1!
    {opt_xc, _, _} =
      setup_optional_prompt([%{label: :tomb, card_def: synthetic_tomb()}], [
        {:mana, %{X: 1, C: 1}}
      ])

    desc_xc = Projection.describe_prompt(opt_xc, "seat1")
    bxc = PaymentBounds.optional_x_bounds(opt_xc, "seat1", desc_xc)
    assert bxc.zero_allowed? == true
    assert bxc.zero_auto_verdict == {:error, :cannot_pay}
    assert bxc.zero_all_verdict == :ok
    assert bxc.auto_reachable_values == []
    assert bxc.all_reachable_values == [0, 1]
    assert bxc.manual_only_values == [0, 1]
    assert bxc.definitely_unpayable? == false

    # C. {X}{R} on Plains only: fixed {R} unpayable at X=0 and all X -> proven definitely_unpayable? -> engine-forced decline!
    {opt_xr, _, _} =
      setup_optional_prompt(
        [%{card_def: basic_land("Plains", "Plains")}],
        [{:mana, %{X: 1, R: 1}}]
      )

    desc_xr = Projection.describe_prompt(opt_xr, "seat1")
    prep_xr = PaymentBounds.prepare_prompt(opt_xr, "seat1", desc_xr)
    assert prep_xr.disposition == :engine_forced
    assert prep_xr.forced_answer == {:ok, false}
    assert prep_xr.reason == :definitely_unpayable
    assert prep_xr.prompt.payment_bounds.definitely_unpayable? == true

    # D. {X} + {:pay_life, 2} fixed life component at X=0: payable at 20 life, proven unpayable at 1 life
    {opt_life_ok, _, _} =
      setup_optional_prompt([], [{:mana, %{X: 1}}, {:pay_life, 2}], life: 20)

    b_life_ok =
      PaymentBounds.optional_x_bounds(
        opt_life_ok,
        "seat1",
        Projection.describe_prompt(opt_life_ok, "seat1")
      )

    assert b_life_ok.zero_auto_verdict == :ok
    assert b_life_ok.auto_reachable_values == [0]
    assert b_life_ok.definitely_unpayable? == false

    {opt_life_low, _, _} =
      setup_optional_prompt([], [{:mana, %{X: 1}}, {:pay_life, 2}], life: 1)

    prep_life_low =
      PaymentBounds.prepare_prompt(
        opt_life_low,
        "seat1",
        Projection.describe_prompt(opt_life_low, "seat1")
      )

    assert prep_life_low.disposition == :engine_forced
    assert prep_life_low.forced_answer == {:ok, false}
    assert prep_life_low.prompt.payment_bounds.zero_auto_verdict == {:error, :insufficient_life}

    # E. Fixed optional cost ({:boolean, _}) and P12 announcement :choose_x ({:integer_range, _}) remain strictly distinct
    {fixed_opt, _, _} =
      setup_optional_prompt(
        [%{card_def: synthetic_tomb()}],
        [{:mana, %{generic: 2}}]
      )

    fixed_desc = Projection.describe_prompt(fixed_opt, "seat1")
    assert {:boolean, _} = fixed_desc.choice_spec
    refute PaymentBounds.optional_x_prompt?(fixed_desc)
    assert PaymentBounds.classify_optional_x_answer(fixed_desc, true) == :standard
    fixed_prep = PaymentBounds.prepare_prompt(fixed_opt, "seat1", fixed_desc)
    assert fixed_prep.prompt.payment_bounds.kind == :pay_optional_cost

    {:ok, st_x, l_x} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{"seat1" => %{hand: [%{label: :sp, card_def: x_gain_spell()}]}, "seat2" => %{}},
        seed: 902
      })

    sp_oid = Projection.omniscient(st_x).entity_to_object[l_x.sp]

    {:awaiting_input, "seat1", %{kind: :choose_x}, ch_x, _} =
      Engine.handle_action(st_x, "seat1", {:cast_spell, sp_oid, %{using: :normal}})

    ch_desc = Projection.describe_prompt(ch_x, "seat1")
    assert {:integer_range, _} = ch_desc.choice_spec
    refute PaymentBounds.optional_x_prompt?(ch_desc)

    # F. Shared exclusion via manland_exclude_oid removes Tomb from feasibility AND matches execution
    excl_bounds =
      PaymentBounds.optional_x_bounds(opt_x, "seat1", desc_x,
        optional_x_sources: :all_sources,
        manland_exclude_oid: tomb_oid
      )

    assert excl_bounds.manland_exclude_oid == tomb_oid
    assert excl_bounds.auto_reachable_values == [0]
    assert excl_bounds.all_reachable_values == [0]
    assert excl_bounds.manual_only_values == []

    # Same exclusion rejects {:auto_pay_optional_x, 2, :all_sources} at execution time
    assert {:error, :insufficient_mana} =
             Preme.Playtest.Attempt.run(
               opt_x,
               "seat1",
               {:auto_pay_optional_x, 2, :all_sources},
               manland_exclude_oid: tomb_oid
             )

    # G. min: 1 (zero disallowed) omits 0 cleanly
    desc_min1 = put_in(desc_x.choice_spec, {:optional_amount, %{spec_x | min: 1}})
    b_min1 = PaymentBounds.optional_x_bounds(opt_x, "seat1", desc_min1)
    assert b_min1.zero_allowed? == false
    assert b_min1.min == 1
    assert b_min1.auto_reachable_values == []
    assert b_min1.all_reachable_values == [1, 2]
  end

  # --- 2. Four-way distinction, policies, DecisionClient + Decision.scorer + heuristic + scorer failure ---

  test "all-sources permission prefers a verified Tomb payment over auto uncertainty and keeps overlapping unknowns on auto" do
    {state, _, _} =
      setup_optional_prompt([%{card_def: optional_well()}, %{card_def: synthetic_tomb()}], [
        {:mana, %{X: 1}}
      ])

    pid = "seat1"
    view = Projection.for_player(state, pid)

    prompt =
      PaymentBounds.enrich_prompt(state, pid, Projection.describe_prompt(state, pid),
        optional_x_sources: :all_sources
      )

    bounds = prompt.payment_bounds
    assert 2 in bounds.auto_unknown_values
    assert 2 in bounds.manual_only_values
    assert 3 in bounds.auto_unknown_values
    assert 3 in bounds.all_unknown_values

    for {label, x, policy} <- [
          {"Pay X = 0", 0, :auto},
          {"Pay X = 2 (all sources / side effects)", 2, :all_sources},
          {"Pay X = 3 (unverified)", 3, :auto}
        ] do
      ctx =
        DecisionClient.new_ctx(
          backend: :local,
          optional_x_sources: :all_sources,
          local_scorer: label_scorer(self(), label)
        )

      {action, trace, _} = DecisionClient.answer_prompt(view, prompt, [], ctx)
      assert_receive {:local_req, req}
      criteria = req.questions["optional_x"]["criteria"]
      assert criteria[trace.chosen_key] == label

      assert Enum.count(Map.values(criteria), &Regex.match?(~r/^Pay X = #{x}\b/, &1)) == 1
      assert action == {:auto_pay_optional_x, x, policy}
      assert trace.optional_x_decision.permitted_policy == :all_sources
      assert trace.optional_x_decision.source_policy == policy
      assert trace.optional_x_decision.explicit_opt_in? == (policy == :all_sources)
      refute trace.fallback?

      if x == 3 do
        assert DecisionClient.fallback_prompt_candidates(view, prompt, action) == []

        for source <- [:auto, :all_sources] do
          assert {:error, {:unsure, :set_aside_sources}} =
                   Preme.Playtest.Attempt.run(state, pid, {:auto_pay_optional_x, x, source}, [])
        end
      else
        assert {:ok, _, _} = Preme.Playtest.Attempt.run(state, pid, action, [])
      end
    end
  end

  test "keeps verified, unknown, excluded, and out-of-window values distinct across local scorer, Decision.scorer, heuristic, scorer failure, and retries" do
    # Board: Mountain (land :auto) + Synthetic Sol (artifact :auto, excluded under :lands_only) +
    # Synthetic Tomb (side-effect :all_sources only) + Optional Well (unknown :set_aside_sources)
    {opt_st, _, _} =
      setup_optional_prompt(
        [
          %{card_def: basic_land("Mountain", "Mountain")},
          %{card_def: mana_rock()},
          %{card_def: synthetic_tomb()},
          %{card_def: optional_well()}
        ],
        [{:mana, %{X: 1}}]
      )

    proj = Projection.for_player(opt_st, "seat1")
    desc = Projection.describe_prompt(opt_st, "seat1")

    # :lands_only excludes Synthetic Sol (2) and Tomb (2) -> verified [0, 1], unknown [2] (Optional Well), excluded [2, 3, 4, 5]
    b_lands =
      PaymentBounds.optional_x_bounds(opt_st, "seat1", desc, optional_x_sources: :lands_only)

    assert b_lands.source_policy == :lands_only
    assert b_lands.lands_only_reachable_values == [0, 1]
    assert 2 in b_lands.lands_only_unknown_values
    assert 2 in b_lands.policy_excluded_values
    assert 3 in b_lands.policy_excluded_values

    # Out-of-window bounds (menu_limit: 1, min: 1)
    b_win = PaymentBounds.optional_x_bounds(opt_st, "seat1", desc, min: 1, menu_limit: 1)
    assert b_win.window_min == 1
    assert b_win.probed_max == 2
    assert b_win.unexamined_below? == true
    assert b_win.unexamined_above? == true
    assert b_win.out_of_window? == true

    # Structural / policy errors never become definitely_unpayable?
    b_bad_pol = PaymentBounds.optional_x_bounds(opt_st, "seat1", desc, optional_x_sources: :bogus)
    assert b_bad_pol.error == :invalid_source_policy
    assert b_bad_pol.definitely_unpayable? == false

    b_stale = PaymentBounds.optional_x_bounds(opt_st, "seat1", %{desc | id: desc.id + 77})
    assert b_stale.error == :prompt_id_mismatch
    assert b_stale.definitely_unpayable? == false

    # Synthetic Tomb alone ({X}): compare :auto default, :all_sources opt-in, Decision.scorer, heuristic, scorer failure
    {tomb_st, _, _} =
      setup_optional_prompt([%{card_def: synthetic_tomb()}], [{:mana, %{X: 1}}])

    tomb_proj = Projection.for_player(tomb_st, "seat1")
    tomb_desc = Projection.describe_prompt(tomb_st, "seat1")
    tomb_enr = PaymentBounds.enrich_prompt(tomb_st, "seat1", tomb_desc)

    # 1. Default :auto local scorer sees Pay X = 0 and Decline payment; Tomb's [1, 2] are excluded!
    ctx_auto =
      DecisionClient.new_ctx(backend: :local, local_scorer: label_scorer(self(), ~r/Pay X = 0/))

    {ans_auto, trace_auto, _} = DecisionClient.answer_prompt(tomb_proj, tomb_enr, [], ctx_auto)
    assert ans_auto == {:auto_pay_optional_x, 0, :auto}
    assert trace_auto.fallback? == false
    assert trace_auto.optional_x_policy == :auto
    assert trace_auto.optional_x_decision.kind == :pay
    assert trace_auto.optional_x_decision.amount == 0
    assert trace_auto.optional_x_decision.source_policy == :auto
    assert trace_auto.optional_x_decision.explicit_opt_in? == false
    assert trace_auto.optional_x_decision.verified_values == [0]
    assert trace_auto.optional_x_decision.excluded_values == [1, 2]
    assert_receive {:local_req, req_auto}
    refute contains_game_state?(req_auto)

    assert Enum.sort(Map.values(req_auto.questions["optional_x"]["criteria"])) == [
             "Decline payment",
             "Pay X = 0"
           ]

    assert req_auto.questions["optional_x"]["instructions"] =~ "Excluded by :auto policy"

    # 2. Explicit opt-in :all_sources via Decision.scorer numbered selector:
    # keeps state, credentials, and raw engine terms strictly out of the selector!
    parent = self()

    num_ctx =
      DecisionClient.new_ctx(
        backend: :local,
        api_key: "super-secret-token",
        optional_x_sources: :all_sources,
        local_scorer:
          Decision.scorer(fn menu ->
            send(parent, {:num_menu, menu})
            (Enum.find_index(menu.labels, &(&1 =~ "Pay X = 2")) || 0) + 1
          end)
      )

    {ans_num, trace_num, _} = DecisionClient.answer_prompt(tomb_proj, tomb_enr, [], num_ctx)
    assert ans_num == {:auto_pay_optional_x, 2, :all_sources}
    assert trace_num.fallback? == false
    assert trace_num.optional_x_policy == :all_sources
    assert trace_num.optional_x_decision.kind == :pay
    assert trace_num.optional_x_decision.amount == 2
    assert trace_num.optional_x_decision.source_policy == :all_sources
    assert trace_num.optional_x_decision.explicit_opt_in? == true
    assert trace_num.optional_x_decision.verified_values == [0, 1, 2]
    assert trace_num.optional_x_decision.excluded_values == []
    assert is_binary(trace_num.chosen_key)
    assert trace_num.choice_probabilities[trace_num.chosen_key] == 1.0

    assert_receive {:num_menu, menu}
    refute Map.has_key?(menu, :ctx)
    refute Map.has_key?(menu, :api_key)
    refute Map.has_key?(menu, :card_store)
    refute contains_game_state?(menu)
    assert menu.key == "optional_x"

    assert Enum.sort(menu.labels) == [
             "Decline payment",
             "Pay X = 0",
             "Pay X = 1 (all sources / side effects)",
             "Pay X = 2 (all sources / side effects)"
           ]

    # Invalid index from Decision.scorer falls back conservatively to Decline (never widens or crashes)
    bad_num_ctx =
      DecisionClient.new_ctx(
        backend: :local,
        optional_x_sources: :all_sources,
        local_scorer: Decision.scorer(fn _menu -> 999 end)
      )

    {ans_bad_num, trace_bad_num, _} =
      DecisionClient.answer_prompt(tomb_proj, tomb_enr, [], bad_num_ctx)

    assert ans_bad_num == false
    assert trace_bad_num.fallback? == true
    assert trace_bad_num.fallback_reason =~ "invalid_selection"
    assert trace_bad_num.optional_x_decision.kind == :decline

    # 3. Heuristic backend traces deliberate decline with offered options
    heur_ctx = DecisionClient.new_ctx(backend: :heuristic)
    {ans_h, trace_h, _} = DecisionClient.answer_prompt(tomb_proj, tomb_enr, [], heur_ctx)
    assert ans_h == false
    assert trace_h.fallback? == false
    assert trace_h.headline == "Decline payment"
    assert Enum.map(trace_h.options, & &1.label) == ["Pay X = 0", "Decline payment"]
    assert trace_h.optional_x_decision.kind == :decline
    assert trace_h.optional_x_decision.excluded_values == [1, 2]

    # 4. Scorer failure fallback declines conservatively and preserves optional_x metadata
    fail_ctx =
      DecisionClient.new_ctx(
        backend: :local,
        optional_x_sources: :all_sources,
        local_scorer: fn _ -> {:error, :simulated_boom} end
      )

    {ans_fail, trace_fail, _} = DecisionClient.answer_prompt(tomb_proj, tomb_enr, [], fail_ctx)
    assert ans_fail == false
    assert trace_fail.fallback? == true
    assert trace_fail.fallback_reason =~ "simulated_boom"
    assert trace_fail.optional_x_policy == :all_sources
    assert trace_fail.optional_x_decision.kind == :decline

    # 5. Retries: fallback_prompt_candidates NEVER turns a rejected explicit payment into decline or smaller X
    assert [] ==
             DecisionClient.fallback_prompt_candidates(
               tomb_proj,
               tomb_enr,
               {:auto_pay_optional_x, 2, :auto}
             )

    assert [] ==
             DecisionClient.fallback_prompt_candidates(
               tomb_proj,
               tomb_enr,
               {:auto_pay_x, 2, :auto}
             )

    assert [] ==
             DecisionClient.fallback_prompt_candidates(
               tomb_proj,
               tomb_enr,
               {:pay_x, 2, %{pay: %{C: 2}}}
             )

    assert [] == DecisionClient.fallback_prompt_candidates(tomb_proj, tomb_enr, true)

    # 6. Policy-constrained decline on {X}{C} Tomb under :auto (no automatic widening!)
    {xc_st, _, _} =
      setup_optional_prompt([%{card_def: synthetic_tomb()}], [{:mana, %{X: 1, C: 1}}])

    xc_proj = Projection.for_player(xc_st, "seat1")

    xc_enr =
      PaymentBounds.enrich_prompt(xc_st, "seat1", Projection.describe_prompt(xc_st, "seat1"))

    {xc_ans, xc_trace, _} = DecisionClient.answer_prompt(xc_proj, xc_enr, [], ctx_auto)
    assert xc_ans == false
    assert xc_trace.fallback? == true
    assert xc_trace.fallback_reason =~ "limited_search_auto_policy_unavailable"
    assert xc_trace.optional_x_decision.kind == :decline
    assert xc_trace.optional_x_decision.excluded_values == [0, 1]

    # Unused proj check on multi-source board
    enr_lands =
      PaymentBounds.enrich_prompt(opt_st, "seat1", desc, optional_x_sources: :lands_only)

    ctx_lands =
      DecisionClient.new_ctx(
        backend: :local,
        optional_x_sources: :lands_only,
        local_scorer: label_scorer(self(), ~r/Pay X = 1/)
      )

    {ans_lands, trace_lands, _} = DecisionClient.answer_prompt(proj, enr_lands, [], ctx_lands)
    assert ans_lands == {:auto_pay_optional_x, 1, :lands_only}
    assert trace_lands.optional_x_decision.source_policy == :lands_only
    assert trace_lands.optional_x_decision.explicit_opt_in? == false
  end

  # --- 3. Real Recorder: BOTH seats, 1 tap / 1 damage / 1 spend, zero vs decline, Replay + v4 Reproducer ---

  @tag :tmp_dir
  test "real Recorder executes opt-in {:auto_pay_optional_x, 2, :all_sources} for both seats (local scorer & Decision.scorer) with exact events and v4 + Replay round-trips",
       %{tmp_dir: dir} do
    tombs = Enum.map(1..6, &synthetic_tomb/1)
    surge = optional_x_spell("Tomb Surge", [{:mana, %{X: 1}}])
    {store, pool, deck} = deck_fixture(tombs, surge, "d9-tomb-surge")

    # --- Seat 1 with local_scorer + explicit :all_sources opt-in ---
    seat1_opts = [
      backend: :local,
      optional_x_sources: :all_sources,
      local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 2/)
    ]

    seat2_heur = [backend: :heuristic]

    seed1 = find_seat_optional_seed(deck, deck, store, pool, "seat1", seat1_opts, seat2_heur)
    assert is_integer(seed1)

    {:ok, r1, d1} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed1,
        max_turns: 3,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat1_client_opts: Keyword.delete(seat1_opts, :backend),
        seat2_backend: :heuristic
      )

    assert r1.decision_options["seat1"].optional_x_sources == :all_sources
    assert r1.decision_options["seat2"].optional_x_sources == :auto
    assert r1.unrecorded_options == []
    assert d1.substitutions == 0
    assert d1.findings == []

    s1_att =
      Enum.find(d1.attempts, &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost))

    assert s1_att.action == {:auto_pay_optional_x, 2, :all_sources}
    assert s1_att.source == :policy
    assert s1_att.outcome == :ok
    assert is_integer(s1_att.decision_ref)
    assert {"seat1", {:auto_pay_optional_x, 2, :all_sources}} in d1.action_log

    s1_beat = Enum.find(r1.beats, &(&1.decision && &1.decision.id == s1_att.decision_ref))
    assert s1_beat.decision.attempted_action == {:auto_pay_optional_x, 2, :all_sources}
    assert s1_beat.decision.applied_action == {:auto_pay_optional_x, 2, :all_sources}
    assert s1_beat.decision.substituted? == false
    assert s1_beat.decision.optional_x_policy == :all_sources
    assert s1_beat.decision.optional_x_decision.amount == 2
    assert s1_beat.decision.optional_x_decision.source_policy == :all_sources
    assert s1_beat.decision.optional_x_decision.explicit_opt_in? == true

    # Exact event counts: 1 tap, 1 damage event (2 dmg to seat1), 1 mana spend (%{C: 2}), life 20 -> 18 -> 20
    s1_evs = Enum.map(s1_beat.event_log, & &1.event)
    assert Enum.count(s1_evs, &(&1.type == :tap_permanent)) == 1
    dmgs1 = Enum.filter(s1_evs, &(&1.type == :deal_damage))
    assert length(dmgs1) == 1
    assert hd(dmgs1).amount == 2
    spends1 = Enum.filter(s1_evs, &(&1.type == :spend_mana))
    assert length(spends1) == 1
    assert hd(spends1).allocation == %{C: 2}
    assert s1_beat.projection.pending_prompt == nil
    assert s1_beat.projection.players["seat1"].life == 20

    # Lossless Replay + Reproducer v4 round-trip
    p1 = Path.join(dir, "d9_seat1.json.gz")
    assert {:ok, _} = Replay.save!(r1, p1)
    assert {:ok, loaded1} = Replay.load(p1)
    assert Map.delete(loaded1, :file_size_bytes) == r1

    etf1 = Reproducer.save_bundle(dir, d1.decks, d1, %{card_store_digest: d1.card_store_digest})
    assert {:clean, _} = Reproducer.verify_bundle(etf1, store)

    # --- Seat 2 with Decision.scorer numbered selector + explicit :all_sources opt-in ---
    seat2_num_opts = [
      backend: :local,
      optional_x_sources: :all_sources,
      local_scorer: game_numbered_selector("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 2/, self())
    ]

    seed2 = find_seat_optional_seed(deck, deck, store, pool, "seat2", seat2_heur, seat2_num_opts)
    assert is_integer(seed2)

    {:ok, r2, d2} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed2,
        max_turns: 3,
        card_store: store,
        pool: pool,
        seat1_backend: :heuristic,
        seat2_backend: :local,
        seat2_client_opts: Keyword.delete(seat2_num_opts, :backend)
      )

    assert r2.decision_options["seat1"].optional_x_sources == :auto
    assert r2.decision_options["seat2"].optional_x_sources == :all_sources
    assert d2.substitutions == 0

    s2_att =
      Enum.find(d2.attempts, &(&1.player_id == "seat2" and &1.prompt_kind == :pay_optional_cost))

    assert s2_att.action == {:auto_pay_optional_x, 2, :all_sources}
    assert s2_att.source == :policy
    assert s2_att.outcome == :ok

    s2_beat = Enum.find(r2.beats, &(&1.decision && &1.decision.id == s2_att.decision_ref))
    assert s2_beat.decision.optional_x_decision.amount == 2
    assert s2_beat.decision.optional_x_decision.source_policy == :all_sources
    assert s2_beat.decision.optional_x_decision.explicit_opt_in? == true
    assert is_binary(s2_beat.decision.chosen_key)

    s2_evs = Enum.map(s2_beat.event_log, & &1.event)
    assert Enum.count(s2_evs, &(&1.type == :tap_permanent)) == 1
    assert Enum.count(s2_evs, &(&1.type == :deal_damage and &1.amount == 2)) == 1
    assert Enum.count(s2_evs, &(&1.type == :spend_mana and &1.allocation == %{C: 2})) == 1

    p2 = Path.join(dir, "d9_seat2.json.gz")
    assert {:ok, _} = Replay.save!(r2, p2)
    assert {:ok, loaded2} = Replay.load(p2)
    assert Map.delete(loaded2, :file_size_bytes) == r2

    etf2 = Reproducer.save_bundle(dir, d2.decks, d2, %{card_store_digest: d2.card_store_digest})
    assert {:clean, _} = Reproducer.verify_bundle(etf2, store)

    # --- Pay X = 0 vs Deliberate policy decline on the same seed ---
    {:ok, r_zero, d_zero} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed1,
        max_turns: 3,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat1_client_opts: [
          local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 0/)
        ],
        seat2_backend: :heuristic
      )

    z_att =
      Enum.find(
        d_zero.attempts,
        &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
      )

    assert z_att.action == {:auto_pay_optional_x, 0, :auto}
    assert z_att.outcome == :ok
    z_beat = Enum.find(r_zero.beats, &(&1.decision && &1.decision.id == z_att.decision_ref))
    assert z_beat.decision.optional_x_decision.kind == :pay
    assert z_beat.decision.optional_x_decision.amount == 0
    assert z_beat.decision.optional_x_decision.source_policy == :auto
    assert z_beat.projection.players["seat1"].life == 20
    assert Enum.count(z_beat.event_log, &(&1.event.type == :tap_permanent)) == 0
    assert Enum.count(z_beat.event_log, &(&1.event.type == :deal_damage)) == 0

    {:ok, r_dec, d_dec} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed1,
        max_turns: 3,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat1_client_opts: [
          local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Decline payment/)
        ],
        seat2_backend: :heuristic
      )

    dec_att =
      Enum.find(
        d_dec.attempts,
        &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
      )

    assert match?({:respond, _, false}, dec_att.action)
    assert dec_att.source == :policy
    assert dec_att.outcome == :ok
    dec_beat = Enum.find(r_dec.beats, &(&1.decision && &1.decision.id == dec_att.decision_ref))
    assert dec_beat.decision.fallback? == false
    assert dec_beat.decision.substituted? == false
    assert dec_beat.decision.optional_x_decision.kind == :decline
    assert dec_beat.decision.optional_x_decision.amount == nil
    assert dec_beat.projection.players["seat1"].life == 15
  end

  # --- 4. Fail-closed rejections: :auto on Tomb, malformed requests, old auto/pool forms, unknown feasibility ---

  @tag :tmp_dir
  test "rejected explicit payments, malformed requests, old forms, and unknown feasibility fail closed with unchanged state, prompt, and tamper-sensitive v4 bundles",
       %{tmp_dir: dir} do
    tombs = Enum.map(1..6, &synthetic_tomb/1)
    surge = optional_x_spell("Tomb Surge", [{:mana, %{X: 1}}])
    {store, pool, deck} = deck_fixture(tombs, surge, "d9-fail-closed")

    seat1_opts = [
      backend: :local,
      local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 0/)
    ]

    seed =
      find_seat_optional_seed(deck, deck, store, pool, "seat1", seat1_opts, backend: :heuristic)

    assert is_integer(seed)

    rejection_cases = [
      {"explicit_auto_on_tomb", {:auto_pay_optional_x, 2, :auto},
       {:auto_pay_optional_x, 2, :auto}, :insufficient_mana},
      {"malformed_arity", {:auto_pay_optional_x}, {:auto_pay_optional_x},
       :invalid_optional_x_action},
      {"malformed_negative_x", {:auto_pay_optional_x, -1, :auto},
       {:auto_pay_optional_x, -1, :auto}, :invalid_x_value},
      {"malformed_bad_policy", {:auto_pay_optional_x, 2, :bogus},
       {:auto_pay_optional_x, 2, :bogus}, :invalid_source_policy},
      {"boolean_true", true, :respond_wrapped, :invalid_optional_cost_response},
      {"old_auto_form", {:auto_pay_x, 2, :auto}, :respond_wrapped, :insufficient_mana},
      {"old_auto_all_sources", {:auto_pay_x, 2, :all_sources}, :respond_wrapped,
       :invalid_optional_cost_response},
      {"old_pool_form_empty", {:pay_x, 2, %{pay: %{C: 2}}}, :respond_wrapped, :insufficient_mana}
    ]

    for {case_name, injected, expected_shape, expected_reason} <- rejection_cases do
      override = fn
        :prompt, "seat1", %{kind: :pay_optional_cost}, _proposed -> injected
        _, _, _, proposed -> proposed
      end

      {:ok, replay, diag} =
        Recorder.record_with_diagnostics(deck, deck,
          seed: seed,
          max_turns: 3,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat1_client_opts: Keyword.delete(seat1_opts, :backend),
          seat2_backend: :heuristic,
          decision_override: override
        )

      assert diag.status == :stalled, "#{case_name} must stall fail-closed"

      opt_atts =
        Enum.filter(
          diag.attempts,
          &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
        )

      # Exactly ONE attempt for this prompt — NEVER followed by decline, smaller X, or wider policy!
      assert [att] = opt_atts,
             "#{case_name} produced unexpected follow-up attempts: #{inspect(opt_atts)}"

      assert att.source == :policy
      assert att.outcome == {:error, expected_reason}
      assert att.step_before == att.step_after
      assert Reproducer.classify_finding(att) == :policy_mistake

      case expected_shape do
        :respond_wrapped -> assert {:respond, _, ^injected} = att.action
        exact -> assert att.action == exact
      end

      # Unchanged state & prompt preserved on beat
      beat = Enum.find(replay.beats, &(&1.decision && &1.decision.id == att.decision_ref))
      assert beat != nil
      assert beat.decision.attempted_action == att.action
      assert beat.decision.applied_action == nil
      assert beat.decision.substituted? == true
      assert beat.decision.recovery.path == :optional_x_payment_rejected
      assert beat.decision.recovery.reason == expected_reason
      assert beat.event_log == []
      assert beat.projection.players["seat1"].life == 20
      assert beat.projection.pending_prompt.kind == :pay_optional_cost
      assert beat.projection.pending_prompt.waiting_for == "seat1"
      assert is_integer(att.prompt_id)

      tomb_on_bf =
        Enum.find(
          beat.projection.battlefield,
          &(&1.controller_id == "seat1" and String.starts_with?(&1.name, "Synthetic Tomb"))
        )

      assert tomb_on_bf.tapped? == false

      # Replay round-trip + Reproducer v4 clean verification
      rpath = Path.join(dir, "rej_#{case_name}.json.gz")
      assert {:ok, _} = Replay.save!(replay, rpath)
      assert {:ok, loaded} = Replay.load(rpath)
      assert Map.delete(loaded, :file_size_bytes) == replay

      etf =
        Reproducer.save_bundle(Path.join(dir, case_name), diag.decks, diag, %{
          card_store_digest: diag.card_store_digest
        })

      assert {:clean, _} = Reproducer.verify_bundle(etf, store)

      # Tampering check on the primary {:auto_pay_optional_x, 2, :auto} case:
      # widening to :all_sources or turning into decline MUST diverge on verify_bundle!
      if case_name == "explicit_auto_on_tomb" do
        tampered_widen =
          %{
            diag
            | attempts:
                Enum.map(diag.attempts, fn
                  %{attempt_index: idx} = a when idx == att.attempt_index ->
                    %{a | action: {:auto_pay_optional_x, 2, :all_sources}}

                  a ->
                    a
                end)
          }

        t_etf =
          Reproducer.save_bundle(Path.join(dir, "tamper_widen"), diag.decks, tampered_widen, %{
            card_store_digest: diag.card_store_digest
          })

        assert {:error, {:diverged, _, _, :ok}} = Reproducer.verify_bundle(t_etf, store)
      end
    end

    # Valid old pool form {:pay_x, 0, %{pay: %{}}} still succeeds cleanly through Recorder
    pool_zero_override = fn
      :prompt, "seat1", %{kind: :pay_optional_cost}, _proposed -> {:pay_x, 0, %{pay: %{}}}
      _, _, _, proposed -> proposed
    end

    {:ok, _r_p0, d_p0} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed,
        max_turns: 3,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat1_client_opts: Keyword.delete(seat1_opts, :backend),
        seat2_backend: :heuristic,
        decision_override: pool_zero_override
      )

    p0_att =
      Enum.find(
        d_p0.attempts,
        &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
      )

    assert {:respond, _, {:pay_x, 0, %{pay: %{}}}} = p0_att.action
    assert p0_att.outcome == :ok

    # Unknown feasibility (Optional Well) fails closed with {:error, {:unsure, :set_aside_sources}}
    wells = Enum.map(1..6, &optional_well/1)
    {w_store, w_pool, w_deck} = deck_fixture(wells, surge, "d9-well-unsure")

    w_seat1_opts = [
      backend: :local,
      optional_x_sources: :all_sources,
      local_scorer: game_local_scorer("Optional Well", "Tomb Surge", ~r/Pay X = 1/)
    ]

    w_seed =
      find_seat_optional_seed(w_deck, w_deck, w_store, w_pool, "seat1", w_seat1_opts,
        backend: :heuristic
      )

    assert is_integer(w_seed)

    {:ok, w_replay, w_diag} =
      Recorder.record_with_diagnostics(w_deck, w_deck,
        seed: w_seed,
        max_turns: 3,
        card_store: w_store,
        pool: w_pool,
        seat1_backend: :local,
        seat1_client_opts: Keyword.delete(w_seat1_opts, :backend),
        seat2_backend: :heuristic
      )

    assert w_diag.status == :stalled

    assert [w_att] =
             Enum.filter(
               w_diag.attempts,
               &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
             )

    assert w_att.action == {:auto_pay_optional_x, 1, :auto}
    assert w_att.outcome == {:error, {:unsure, :set_aside_sources}}
    w_beat = Enum.find(w_replay.beats, &(&1.decision && &1.decision.id == w_att.decision_ref))
    assert w_beat.decision.attempted_action == w_att.action
    assert w_beat.decision.optional_x_decision.permitted_policy == :all_sources
    assert w_beat.decision.optional_x_decision.source_policy == :auto
    assert 1 in w_beat.decision.optional_x_decision.unknown_values
    assert w_beat.decision.applied_action == nil
    assert w_beat.decision.recovery.path == :optional_x_payment_rejected
    assert w_beat.decision.recovery.reason == {:unsure, :set_aside_sources}
    assert w_beat.projection.pending_prompt.kind == :pay_optional_cost

    w_rpath = Path.join(dir, "well_unsure.json.gz")
    assert {:ok, _} = Replay.save!(w_replay, w_rpath)
    assert {:ok, w_loaded} = Replay.load(w_rpath)
    assert Map.delete(w_loaded, :file_size_bytes) == w_replay

    # Unknown feasibility via bounded planner cutoff (Loop Fountain at X = 200)
    # fails closed AND verifies cleanly through Reproducer.verify_bundle/2!
    loop_fountains =
      for i <- 1..6 do
        name = if i == 1, do: "Loop Fountain", else: "Loop Fountain #{i}"

        card(name,
          types: [:land],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              mana_ability?: true,
              source_zones: [:battlefield],
              cost: [{:pay_life, 1}],
              effect: {:seq, [{:add_mana, :W, 1}, {:change_life, :gain, :controller, 1}]},
              text: "Pay 1 life: Add {W}. You gain 1 life."
            }
          ]
        )
      end

    {lf_store, lf_pool, lf_deck} = deck_fixture(loop_fountains, surge, "d9-loop-unsure")

    lf_seat1_opts = [
      backend: :local,
      local_scorer: game_local_scorer("Loop Fountain", "Tomb Surge", ~r/Pay X = 0/)
    ]

    lf_seed =
      find_seat_optional_seed(lf_deck, lf_deck, lf_store, lf_pool, "seat1", lf_seat1_opts,
        backend: :heuristic
      )

    assert is_integer(lf_seed)

    lf_override = fn
      :prompt, "seat1", %{kind: :pay_optional_cost}, _proposed ->
        {:auto_pay_optional_x, 200, :all_sources}

      _, _, _, proposed ->
        proposed
    end

    {:ok, lf_replay, lf_diag} =
      Recorder.record_with_diagnostics(lf_deck, lf_deck,
        seed: lf_seed,
        max_turns: 3,
        card_store: lf_store,
        pool: lf_pool,
        seat1_backend: :local,
        seat1_client_opts: Keyword.delete(lf_seat1_opts, :backend),
        seat2_backend: :heuristic,
        decision_override: lf_override
      )

    assert lf_diag.status == :stalled

    assert [lf_att] =
             Enum.filter(
               lf_diag.attempts,
               &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
             )

    assert lf_att.action == {:auto_pay_optional_x, 200, :all_sources}
    assert match?({:error, {:unsure, _}}, lf_att.outcome)
    lf_beat = Enum.find(lf_replay.beats, &(&1.decision && &1.decision.id == lf_att.decision_ref))
    assert lf_beat.decision.applied_action == nil
    assert lf_beat.decision.recovery.path == :optional_x_payment_rejected
    assert lf_beat.projection.pending_prompt.kind == :pay_optional_cost

    lf_etf =
      Reproducer.save_bundle(Path.join(dir, "loop_unsure"), lf_diag.decks, lf_diag, %{
        card_store_digest: lf_diag.card_store_digest
      })

    assert {:clean, _} = Reproducer.verify_bundle(lf_etf, lf_store)

    # Shared exclusion via manland_exclude_oid in live Recorder excludes Tomb from BOTH
    # feasibility and execution, and preserves manland_exclude_oid across v4 Reproducer!
    {:ok, r_probe, _d_probe} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed,
        max_turns: 3,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat1_client_opts: Keyword.delete(seat1_opts, :backend),
        seat2_backend: :heuristic
      )

    first_opt_beat =
      Enum.find(
        r_probe.beats,
        &(&1.decision && &1.decision.player_id == "seat1" &&
            &1.decision.kind == :pay_optional_cost)
      )

    tomb_bf_oid =
      first_opt_beat.projection.battlefield
      |> Enum.find(
        &(&1.controller_id == "seat1" and String.starts_with?(&1.name, "Synthetic Tomb"))
      )
      |> Map.fetch!(:object_id)

    {:ok, r_excl, d_excl} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed,
        max_turns: 3,
        card_store: store,
        pool: pool,
        manland_exclude_oid: tomb_bf_oid,
        seat1_backend: :local,
        seat1_client_opts: [
          optional_x_sources: :all_sources,
          local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 2|Pay X = 0/)
        ],
        seat2_backend: :heuristic
      )

    excl_att =
      Enum.find(
        d_excl.attempts,
        &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
      )

    # Because Tomb was excluded from feasibility, X=2 was NOT offered and seat1 picked X=0!
    assert excl_att.action == {:auto_pay_optional_x, 0, :auto}
    assert excl_att.manland_exclude_oid == tomb_bf_oid
    assert excl_att.outcome == :ok

    excl_beat = Enum.find(r_excl.beats, &(&1.decision && &1.decision.id == excl_att.decision_ref))
    assert excl_beat.decision.optional_x_decision.manland_exclude_oid == tomb_bf_oid
    assert excl_beat.decision.optional_x_decision.verified_values == [0]

    excl_etf =
      Reproducer.save_bundle(Path.join(dir, "excl_ok"), d_excl.decks, d_excl, %{
        card_store_digest: d_excl.card_store_digest
      })

    assert {:clean, _} = Reproducer.verify_bundle(excl_etf, store)

    # And forcing {:auto_pay_optional_x, 2, :all_sources} with Tomb excluded fails closed!
    {:ok, _r_excl_fail, d_excl_fail} =
      Recorder.record_with_diagnostics(deck, deck,
        seed: seed,
        max_turns: 3,
        card_store: store,
        pool: pool,
        manland_exclude_oid: tomb_bf_oid,
        seat1_backend: :local,
        seat1_client_opts: [
          optional_x_sources: :all_sources,
          local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 0/)
        ],
        seat2_backend: :heuristic,
        decision_override: fn
          :prompt, "seat1", %{kind: :pay_optional_cost}, _ ->
            {:auto_pay_optional_x, 2, :all_sources}

          _, _, _, p ->
            p
        end
      )

    assert d_excl_fail.status == :stalled

    assert [excl_fail_att] =
             Enum.filter(
               d_excl_fail.attempts,
               &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
             )

    assert excl_fail_att.action == {:auto_pay_optional_x, 2, :all_sources}
    assert excl_fail_att.manland_exclude_oid == tomb_bf_oid
    assert excl_fail_att.outcome == {:error, :insufficient_mana}

    excl_fail_etf =
      Reproducer.save_bundle(Path.join(dir, "excl_fail"), d_excl_fail.decks, d_excl_fail, %{
        card_store_digest: d_excl_fail.card_store_digest
      })

    assert {:clean, _} = Reproducer.verify_bundle(excl_fail_etf, store)
  end

  # --- 5. Standalone Policy + Decision.scorer + shared preparation vs unenriched Runner ---

  test "standalone Policy shares PaymentBounds.prepare_prompt with Recorder while unenriched Runner never silently declines at zero mana" do
    # A. Shared trusted preparation + standalone Policy + Decision.scorer + Session/Attempt
    {opt_st, labels, e2o} =
      setup_optional_prompt([%{label: :tomb, card_def: synthetic_tomb()}], [{:mana, %{X: 1}}])

    tomb_oid = e2o[labels.tomb]
    parent = self()

    policy_ctx =
      Policy.new_ctx(
        backend: :local,
        optional_x_sources: :all_sources,
        on_trace: fn trace -> send(parent, {:policy_trace, trace}) end,
        local_scorer:
          Decision.scorer(fn menu ->
            send(parent, {:policy_menu, menu})
            (Enum.find_index(menu.labels, &(&1 =~ "Pay X = 2")) || 0) + 1
          end)
      )

    raw_prompt = Projection.describe_prompt(opt_st, "seat1")
    prepared = Policy.prepare_prompt(opt_st, "seat1", raw_prompt, policy_ctx)
    assert prepared.disposition == :decide
    refute contains_game_state?(prepared)

    proj = Projection.for_player(opt_st, "seat1")
    {answer, _next_ctx} = Policy.answer_prompt(proj, prepared.prompt, [], policy_ctx)
    assert answer == {:auto_pay_optional_x, 2, :all_sources}
    assert {:attempt, ^answer} = PaymentBounds.classify_optional_x_answer(prepared.prompt, answer)

    assert_receive {:policy_menu, menu}
    refute contains_game_state?(menu)
    refute Map.has_key?(menu, :ctx)
    assert_receive {:policy_trace, trace}
    assert trace.optional_x_decision.amount == 2
    assert trace.optional_x_decision.source_policy == :all_sources

    session = Session.new()
    {{:ok, final_st, raw_evs}, rec, _session2} = Session.run(session, opt_st, "seat1", answer)
    assert rec.action == {:auto_pay_optional_x, 2, :all_sources}
    assert rec.outcome == :ok
    assert final_st.pending_prompt == nil
    assert final_st.players["seat1"].life == 20
    assert final_st.objects[tomb_oid].tapped? == true
    assert Enum.count(raw_evs, &match?(%Preme.Events.TapPermanent{object_id: ^tomb_oid}, &1)) == 1
    assert Enum.count(raw_evs, &match?(%Preme.Events.DealDamage{amount: 2}, &1)) == 1
    assert Enum.count(raw_evs, &match?(%Preme.Events.SpendMana{allocation: %{C: 2}}, &1)) == 1

    # B. Unenriched prompt at zero mana (0 sources, 0 pool) MUST NOT silently decline ({false, nil, ctx})!
    {zero_st, _, _} = setup_optional_prompt([], [{:mana, %{X: 1}}])
    zero_proj = Projection.for_player(zero_st, "seat1")
    zero_unenriched = Projection.describe_prompt(zero_st, "seat1")

    zero_ctx =
      Policy.new_ctx(
        backend: :local,
        on_trace: fn trace -> send(parent, {:zero_trace, trace}) end,
        local_scorer:
          Decision.scorer(fn menu ->
            send(parent, {:zero_menu, menu})
            (Enum.find_index(menu.labels, &(&1 == "Pay X = 0")) || 0) + 1
          end)
      )

    {zero_ans, _} = Policy.answer_prompt(zero_proj, zero_unenriched, [], zero_ctx)
    assert zero_ans == {:auto_pay_optional_x, 0, :auto}
    assert_receive {:zero_menu, %{labels: z_labels}}
    assert Enum.sort(z_labels) == ["Decline payment", "Pay X = 0"]
    assert_receive {:zero_trace, z_trace}
    assert z_trace.fallback? == false
    assert z_trace.optional_x_decision.amount == 0

    # C. Live unenriched Runner reproducer on Synthetic Tomb:
    # Runner supplies Projection.describe_prompt without PaymentBounds, so Policy estimates avail=1
    # (blind to Tomb's 2-mana yield and damage side effect) and under :auto stalls fail-closed!
    tombs = Enum.map(1..6, &synthetic_tomb/1)
    surge = optional_x_spell("Tomb Surge", [{:mana, %{X: 1}}])
    {store, pool, deck} = deck_fixture(tombs, surge, "d9-runner-repro")

    engine_decks = %{
      "seat1" => PremeAgents.Decks.expand_for_engine(deck, pool),
      "seat2" => PremeAgents.Decks.expand_for_engine(deck, pool)
    }

    seed =
      find_seat_optional_seed(
        deck,
        deck,
        store,
        pool,
        "seat1",
        [
          backend: :local,
          local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 0/)
        ],
        backend: :heuristic
      )

    runner_res =
      Runner.play_game(
        %{store: store},
        engine_decks,
        seed: seed,
        max_turns: 3,
        turn_order: ["seat1", "seat2"],
        check_invariants?: false,
        policies: %{
          "seat1" =>
            {Policy,
             Policy.new_ctx(
               backend: :local,
               local_scorer: game_local_scorer("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 1/)
             )},
          "seat2" => {Policy, Policy.new_ctx(backend: :heuristic)}
        }
      )

    assert runner_res.status == :stalled

    assert {:optional_x_payment_rejected, {:auto_pay_optional_x, 1, :auto}, :insufficient_mana} =
             runner_res.outcome
  end

  test "prepared Runner limits payment menus per seat and executes the selected policy" do
    tombs = Enum.map(1..6, &synthetic_tomb/1)
    surge = optional_x_spell("Tomb Surge", [{:mana, %{X: 1}}])
    {store, pool, deck} = deck_fixture(tombs, surge, "runner")
    cards = PremeAgents.Decks.expand_for_engine(deck, pool)
    decks = %{"seat1" => cards, "seat2" => cards}

    for {sources, pattern, expected} <- [
          {:auto, ~r/Pay X = 0/, {:auto_pay_optional_x, 0, :auto}},
          {:lands_only, ~r/Decline payment/, :decline},
          {:all_sources, ~r/Pay X = 2/, {:auto_pay_optional_x, 2, :all_sources}}
        ] do
      scorer = game_numbered_selector("Synthetic Tomb", "Tomb Surge", pattern, self())
      ctx = Policy.new_ctx(backend: :local, optional_x_sources: sources, local_scorer: scorer)
      other = Policy.new_ctx(backend: :heuristic, optional_x_sources: :all_sources)

      game =
        Runner.play_game(%{store: store}, decks,
          seed: 2,
          max_turns: 2,
          turn_order: ["seat1", "seat2"],
          check_invariants?: false,
          prepare_prompt: %{
            "seat1" => &Policy.prepare_prompt/4,
            "seat2" => &Policy.prepare_prompt/4
          },
          policies: %{"seat1" => {Policy, ctx}, "seat2" => {Policy, other}}
        )

      assert game.status == :turn_limit
      assert_received {:selector_menu, %{kind: :pay_optional_cost, labels: labels}}
      if sources == :auto, do: assert(Enum.sort(labels) == ["Decline payment", "Pay X = 0"])

      entry =
        Enum.find(
          game.attempts,
          &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
        )

      assert entry.outcome == :ok

      if expected == :decline do
        assert {:respond, _, false} = entry.action
      else
        assert entry.action == expected
      end

      drain_menus()

      {:ok, recording, diagnostics} =
        Recorder.record_with_diagnostics(deck, deck,
          seed: 2,
          max_turns: 2,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat1_client_opts: [optional_x_sources: sources, local_scorer: scorer],
          seat2_backend: :heuristic
        )

      assert_received {:selector_menu, %{kind: :pay_optional_cost, labels: ^labels}}

      recorded =
        Enum.find(
          diagnostics.attempts,
          &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
        )

      beat = Enum.find(recording.beats, &(&1.decision && &1.decision.id == recorded.decision_ref))
      assert recorded.action == entry.action
      assert recorded.outcome == entry.outcome
      assert beat.decision.attempted_action == entry.action
      assert beat.decision.applied_action == entry.action
      drain_menus()
    end

    exclude = fn state, pid, prompt, ctx ->
      if prompt.kind == :pay_optional_cost do
        tomb =
          Enum.find(
            Projection.for_player(state, pid).battlefield,
            &(&1.controller_id == pid and String.starts_with?(&1.name, "Synthetic Tomb"))
          )

        send(self(), {:excluded, tomb.object_id})
        Policy.prepare_prompt(state, pid, prompt, %{ctx | manland_exclude_oid: tomb.object_id})
      else
        Policy.prepare_prompt(state, pid, prompt, ctx)
      end
    end

    ctx =
      Policy.new_ctx(
        backend: :local,
        optional_x_sources: :all_sources,
        local_scorer:
          game_numbered_selector("Synthetic Tomb", "Tomb Surge", ~r/Pay X = 0/, self())
      )

    game =
      Runner.play_game(%{store: store}, decks,
        seed: 2,
        max_turns: 2,
        turn_order: ["seat1", "seat2"],
        prepare_prompt: %{"seat1" => exclude},
        policies: %{
          "seat1" => {Policy, ctx},
          "seat2" => {Policy, Policy.new_ctx(backend: :heuristic)}
        }
      )

    assert_received {:excluded, oid}
    assert_received {:selector_menu, %{kind: :pay_optional_cost, labels: labels}}
    assert Enum.sort(labels) == ["Decline payment", "Pay X = 0"]

    entry =
      Enum.find(
        game.attempts,
        &(&1.player_id == "seat1" and &1.prompt_kind == :pay_optional_cost)
      )

    assert entry.manland_exclude_oid == oid
    assert entry.outcome == :ok
  end

  defp drain_menus do
    receive do
      {:selector_menu, _} -> drain_menus()
    after
      0 -> :ok
    end
  end
end
