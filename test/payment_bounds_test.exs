defmodule PremeAgents.PaymentBoundsTest do
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Engine,
    GameState,
    ManaCost,
    ManaPool,
    PaymentPlanner,
    Projection,
    TargetSpec
  }

  alias Preme.Effects.VM
  alias PremeAgents.{DecisionClient, PaymentBounds}

  defp card(name, opts) do
    mana_cost = Keyword.get(opts, :mana_cost)

    %CardDefinition{
      oracle_id: "d7-pb-" <> String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-")),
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

  defp double_rock do
    card("Double Rock",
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

  defp ancient_tomb do
    card("Synthetic Tomb",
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
          text: "{T}: Add {C}{C}. Synthetic Tomb deals 2 damage to you."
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

  defp sorcery_discounter(amount) do
    card("Sorcery Discounter",
      types: [:creature],
      mana_cost: %{U: 1, R: 1},
      colors: [:blue, :red],
      power: 2,
      toughness: 2,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :static,
          filter: {:player, :you},
          modifications: [
            {:rule, {:cost_reduction, %{filter: {:type, :sorcery}, amount: amount}}}
          ]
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

  defp x_blaze_spell do
    card("X Blaze",
      types: [:sorcery],
      mana_cost: %{X: 1, R: 1},
      colors: [:red],
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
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

  defp contains_game_state?(%GameState{}), do: true
  defp contains_game_state?(%_{} = s), do: s |> Map.from_struct() |> contains_game_state?()

  defp contains_game_state?(m) when is_map(m),
    do: Enum.any?(m, fn {k, v} -> contains_game_state?(k) or contains_game_state?(v) end)

  defp contains_game_state?([]), do: false
  defp contains_game_state?([h | t]), do: contains_game_state?(h) or contains_game_state?(t)

  defp contains_game_state?(t) when is_tuple(t),
    do: t |> Tuple.to_list() |> contains_game_state?()

  defp contains_game_state?(_), do: false

  defp capture_scorer(parent, pick_fn \\ fn keys, _crit -> hd(keys) end) do
    fn req ->
      send(parent, {:req, req})

      answers =
        Map.new(req.questions, fn {qk, q} ->
          case q["type"] do
            "choice" ->
              crit = q["criteria"]
              keys = crit |> Map.keys() |> Enum.sort()
              pick = pick_fn.(keys, crit)

              {qk, %{"probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}}

            "noul" ->
              {qk, %{"noul" => 0.85}}
          end
        end)

      {:ok, answers}
    end
  end

  test "unknown.exs regression: Optional Well + X Gain keeps X=5 unknown, never feeds X=5 to bot, never forces singleton 0, and never leaks GameState" do
    pid = "seat1"

    {:ok, st, labels} =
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
        seed: 1
      })

    oid = Projection.omniscient(st).entity_to_object[labels.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, state, _} =
      Engine.handle_action(st, pid, {:cast_spell, oid, %{using: :normal}})

    proj = Projection.for_player(state, pid)
    prompt = Projection.describe_prompt(state, pid)
    enriched = PaymentBounds.enrich_prompt(state, pid, prompt)
    bounds = enriched.payment_bounds

    refute contains_game_state?(enriched)
    assert bounds.kind == :choose_x
    assert bounds.reachable_values == [0]
    assert bounds.verdicts[0] == :reachable
    assert bounds.verdicts[1] == {:unknown, :set_aside_sources}
    assert bounds.verdicts[5] == {:unknown, :set_aside_sources}
    assert bounds.has_unknown? == true
    assert bounds.proven? == false
    assert bounds.exact_max? == false

    ctx =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer:
          capture_scorer(self(), fn keys, crit ->
            Enum.find(keys, &(crit[&1] == "X = 0")) || hd(keys)
          end)
      )

    {ans, trace, _ctx2} = DecisionClient.answer_prompt(proj, enriched, [], ctx)
    assert ans == 0
    assert trace != nil
    assert_receive {:req, req}
    refute contains_game_state?(req)

    q = req.questions["x_val"]
    labels_offered = q["criteria"] |> Map.values() |> Enum.sort()
    assert labels_offered == ["X = 0", "X = 1 (unverified)"]
    refute Enum.any?(labels_offered, &(&1 =~ "X = 5"))
    assert q["instructions"] =~ "do not assume an exact maximum"
    refute q["instructions"] =~ "Exact maximum"

    # Submitting the chosen answer X = 0 (zero mana) puts X Gain directly on the stack
    assert {:ok, after_cast, _} =
             Engine.handle_action(state, pid, {:respond, prompt.id, 0})

    assert length(after_cast.zones.stack) == 1

    # Probe exceptions become {:unknown, {:probe_exception, _}}, never :unreachable or exact_max?
    broken_state = %{state | objects: nil}
    ex_bounds = PaymentBounds.choose_x_bounds(broken_state, pid, prompt, menu_limit: 2)
    assert ex_bounds.reachable_values == []
    assert ex_bounds.unreachable_values == []
    assert ex_bounds.unknown_values == [0, 1, 2]
    assert ex_bounds.has_unknown? == true
    assert ex_bounds.exact_max? == false
    assert ex_bounds.definitely_unpayable? == false
    assert match?({:unknown, {:probe_exception, _}}, ex_bounds.verdicts[0])
  end

  test "proven options alongside an unresolved option preserve both and label only the unverified choice" do
    pid = "seat1"

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :spell, card_def: x_gain_spell()}],
            battlefield: [%{card_def: double_rock()}, %{card_def: optional_well()}]
          },
          "seat2" => %{}
        },
        seed: 2
      })

    oid = Projection.omniscient(st).entity_to_object[labels.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, state, _} =
      Engine.handle_action(st, pid, {:cast_spell, oid, %{using: :normal}})

    proj = Projection.for_player(state, pid)
    enriched = PaymentBounds.enrich_prompt(state, pid, Projection.describe_prompt(state, pid))
    bounds = enriched.payment_bounds

    assert bounds.reachable_values == [0, 1, 2]
    assert 3 in bounds.unknown_values
    assert bounds.has_unknown? == true
    assert bounds.exact_max? == false

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: capture_scorer(self()))
    {_ans, _trace, _} = DecisionClient.answer_prompt(proj, enriched, [], ctx)
    assert_receive {:req, req}

    labels_offered = req.questions["x_val"]["criteria"] |> Map.values() |> Enum.sort()
    assert labels_offered == ["X = 0", "X = 1", "X = 2", "X = 3 (unverified)"]
  end

  test "multi-mana and external discount exceed projection source count and verify X=3 cleanly" do
    pid = "seat1"

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :spell, card_def: x_blaze_spell()}],
            battlefield: [
              %{card_def: double_rock()},
              %{card_def: basic_land("Mountain", "Mountain")},
              %{card_def: sorcery_discounter(1)}
            ]
          },
          "seat2" => %{}
        },
        seed: 3
      })

    oid = Projection.omniscient(st).entity_to_object[labels.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, state, _} =
      Engine.handle_action(st, pid, {:cast_spell, oid, %{using: :normal}})

    proj = Projection.for_player(state, pid)
    assert Projection.mana_summary(proj, pid).untapped_sources == 2

    enriched = PaymentBounds.enrich_prompt(state, pid, Projection.describe_prompt(state, pid))
    bounds = enriched.payment_bounds
    assert bounds.reachable_values == [0, 1, 2, 3]
    assert bounds.unknown_values == []
    assert bounds.max_proven_value == 3

    ctx =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer:
          capture_scorer(self(), fn keys, crit ->
            Enum.find(keys, &(crit[&1] == "X = 3")) || hd(keys)
          end)
      )

    {ans, _trace, _} = DecisionClient.answer_prompt(proj, enriched, [], ctx)
    assert ans == 3
    assert_receive {:req, req}

    assert req.questions["x_val"]["criteria"] |> Map.values() |> Enum.sort() ==
             ["X = 0", "X = 1", "X = 2", "X = 3"]

    {:awaiting_input, ^pid, %{kind: :pay_mana}, pay_st, _} =
      Engine.handle_action(state, pid, {:respond, enriched.id, 3})

    assert {:ok, paid, _} = PaymentPlanner.auto_pay(pay_st, pid, sources: :auto)
    assert length(paid.zones.stack) == 1
  end

  test "non-monotonic target predicates probe full window without stopping at first unreachable value" do
    pid = "seat1"
    mv2 = card("Two Drop", types: [:creature], mana_cost: %{generic: 2}, power: 2, toughness: 2)
    mv4 = card("Four Drop", types: [:creature], mana_cost: %{generic: 4}, power: 4, toughness: 4)
    mountain = basic_land("Mountain", "Mountain")

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :spell, card_def: exact_mv_blast()}],
            battlefield: List.duplicate(%{card_def: mountain}, 4)
          },
          "seat2" => %{
            battlefield: [%{card_def: mv2}, %{card_def: mv4}]
          }
        },
        seed: 4
      })

    oid = Projection.omniscient(st).entity_to_object[labels.spell]

    {:awaiting_input, ^pid, %{kind: :choose_x}, state, _} =
      Engine.handle_action(st, pid, {:cast_spell, oid, %{using: :normal}})

    proj = Projection.for_player(state, pid)
    enriched = PaymentBounds.enrich_prompt(state, pid, Projection.describe_prompt(state, pid))
    bounds = enriched.payment_bounds

    assert bounds.verdicts[0] == :unreachable
    assert bounds.verdicts[1] == :unreachable
    assert bounds.verdicts[2] == :reachable
    assert bounds.verdicts[3] == :unreachable
    assert bounds.verdicts[4] == :reachable
    assert bounds.reachable_values == [2, 4]

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: capture_scorer(self()))
    {_ans, _trace, _} = DecisionClient.answer_prompt(proj, enriched, [], ctx)
    assert_receive {:req, req}
    assert req.questions["x_val"]["criteria"] |> Map.values() |> Enum.sort() == ["X = 2", "X = 4"]
  end

  test "truncated pool-only menu flags truncation explicitly while smaller exact pool proves exact_max?" do
    pid = "seat1"

    {:ok, base_st, labels} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{hand: [%{label: :spell, card_def: x_gain_spell()}]},
          "seat2" => %{}
        },
        seed: 5
      })

    oid = Projection.omniscient(base_st).entity_to_object[labels.spell]

    # 20 floating {R} with menu_limit 12 -> truncated, unexamined_above?, NOT exact_max?
    big_pool = update_in(base_st.players[pid].mana_pool, &ManaPool.add(&1, :R, 20))

    {:awaiting_input, ^pid, %{kind: :choose_x}, big_state, _} =
      Engine.handle_action(big_pool, pid, {:cast_spell, oid, %{using: :normal}})

    big_enriched =
      PaymentBounds.enrich_prompt(big_state, pid, Projection.describe_prompt(big_state, pid),
        menu_limit: 12
      )

    assert big_enriched.payment_bounds.reachable_values == Enum.to_list(0..12)
    assert big_enriched.payment_bounds.truncated? == true
    assert big_enriched.payment_bounds.unexamined_above? == true
    assert big_enriched.payment_bounds.exact_max? == false

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: capture_scorer(self()))

    {_ans, _trace, _} =
      DecisionClient.answer_prompt(Projection.for_player(big_state, pid), big_enriched, [], ctx)

    assert_receive {:req, req}
    assert req.questions["x_val"]["instructions"] =~ "truncated at limit 12"
    refute req.questions["x_val"]["instructions"] =~ "Exact maximum"

    # 4 floating {R} -> exact_max?: true
    small_pool = update_in(base_st.players[pid].mana_pool, &ManaPool.add(&1, :R, 4))

    {:awaiting_input, ^pid, %{kind: :choose_x}, small_state, _} =
      Engine.handle_action(small_pool, pid, {:cast_spell, oid, %{using: :normal}})

    small_bounds =
      PaymentBounds.choose_x_bounds(
        small_state,
        pid,
        Projection.describe_prompt(small_state, pid)
      )

    assert small_bounds.reachable_values == [0, 1, 2, 3, 4]
    assert small_bounds.truncated? == false
    assert small_bounds.unexamined_above? == false
    assert small_bounds.exact_max? == true
    assert small_bounds.max_proven_value == 4
  end

  test "choose_squad handles multi-mana above source count, restricted rejection, and Optional Well uncertainty" do
    pid = "seat1"
    mountain = basic_land("Mountain", "Mountain")

    # 1. Multi-mana Double Rock + Mountain (source count 2 == base MV) allows Squad 1
    {:ok, st_multi, l_multi} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            hand: [%{label: :sq, card_def: squad_creature()}],
            battlefield: [%{card_def: double_rock()}, %{card_def: mountain}]
          },
          "seat2" => %{}
        },
        seed: 6
      })

    sq_oid = Projection.omniscient(st_multi).entity_to_object[l_multi.sq]

    {:awaiting_input, ^pid, %{kind: :choose_squad}, sq_state, _} =
      Engine.handle_action(st_multi, pid, {:cast_spell, sq_oid, %{using: :normal}})

    sq_enriched =
      PaymentBounds.enrich_prompt(sq_state, pid, Projection.describe_prompt(sq_state, pid))

    assert sq_enriched.payment_bounds.reachable_values == [0, 1]
    assert sq_enriched.payment_bounds.unknown_values == []

    ctx =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer:
          capture_scorer(self(), fn keys, crit ->
            Enum.find(keys, &(crit[&1] =~ "Squad = 1")) || hd(keys)
          end)
      )

    {ans, _trace, _} =
      DecisionClient.answer_prompt(Projection.for_player(sq_state, pid), sq_enriched, [], ctx)

    assert ans == 1
    assert_receive {:req, req}

    assert req.questions["squad"]["criteria"] |> Map.values() |> Enum.sort() == [
             "Squad = 0 (no extra copies)",
             "Squad = 1 (+1 copy)"
           ]

    {:awaiting_input, ^pid, %{kind: :pay_mana}, pay_sq, _} =
      Engine.handle_action(sq_state, pid, {:respond, sq_enriched.id, 1})

    assert {:ok, paid_sq, _} = PaymentPlanner.auto_pay(pay_sq, pid, sources: :auto)
    assert length(paid_sq.zones.stack) == 1

    # 2. Restricted Angel Fountain cannot pay Squad 1 on a non-Angel creature
    {:ok, st_restr, l_restr} =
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
              %{card_def: angel_fountain()}
            ]
          },
          "seat2" => %{}
        },
        seed: 7
      })

    sq_oid2 = Projection.omniscient(st_restr).entity_to_object[l_restr.sq]

    {:awaiting_input, ^pid, %{kind: :choose_squad}, sq_state2, _} =
      Engine.handle_action(st_restr, pid, {:cast_spell, sq_oid2, %{using: :normal}})

    restr_bounds =
      PaymentBounds.choose_squad_bounds(
        sq_state2,
        pid,
        Projection.describe_prompt(sq_state2, pid)
      )

    assert restr_bounds.reachable_values == [0]
    assert restr_bounds.verdicts[1] == :unreachable

    # 3. Optional Well preserves Squad 1 as unknown without forcing singleton 0
    {:ok, st_well, l_well} =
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
              %{card_def: optional_well()}
            ]
          },
          "seat2" => %{}
        },
        seed: 8
      })

    sq_oid3 = Projection.omniscient(st_well).entity_to_object[l_well.sq]

    {:awaiting_input, ^pid, %{kind: :choose_squad}, sq_state3, _} =
      Engine.handle_action(st_well, pid, {:cast_spell, sq_oid3, %{using: :normal}})

    well_enriched =
      PaymentBounds.enrich_prompt(sq_state3, pid, Projection.describe_prompt(sq_state3, pid))

    assert well_enriched.payment_bounds.reachable_values == [0]
    assert well_enriched.payment_bounds.verdicts[1] == {:unknown, :set_aside_sources}
    assert well_enriched.payment_bounds.has_unknown? == true

    {_ans3, trace3, _} =
      DecisionClient.answer_prompt(Projection.for_player(sq_state3, pid), well_enriched, [], ctx)

    assert trace3 != nil
    assert_receive {:req, req3}

    assert req3.questions["squad"]["criteria"] |> Map.values() |> Enum.sort() == [
             "Squad = 0 (no extra copies)",
             "Squad = 1 (+1 copy, unverified)"
           ]
  end

  test "optional payments distinguish :auto limits from :all_sources feasibility, preserve uncertainty, and only auto-decline proven unpayable costs" do
    pid = "seat1"

    # 1. Fixed optional cost with Ancient Tomb: :auto cannot pay, :all_sources CAN pay
    {:ok, tomb_st, _} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{pid => %{battlefield: [%{card_def: ancient_tomb()}]}, "seat2" => %{}},
        seed: 9
      })

    {:awaiting_input, ^pid, %{kind: :pay_optional_cost}, tomb_opt, _} =
      VM.run(
        tomb_st,
        {:may_pay_cost, :controller, [{:mana, %{generic: 2}}],
         %{if_paid: {:change_life, :gain, :controller, 5}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    tomb_enriched =
      PaymentBounds.enrich_prompt(tomb_opt, pid, Projection.describe_prompt(tomb_opt, pid))

    tb = tomb_enriched.payment_bounds
    assert tb.auto_verdict == {:error, :cannot_pay}
    assert tb.all_sources_verdict == :ok
    assert tb.auto_payable? == false
    assert tb.all_sources_payable? == true
    assert tb.manual_only? == true
    assert tb.definitely_unpayable? == false

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: capture_scorer(self()))

    {ans_tomb, trace_tomb, _} =
      DecisionClient.answer_prompt(Projection.for_player(tomb_opt, pid), tomb_enriched, [], ctx)

    assert ans_tomb == true
    assert trace_tomb != nil
    assert_receive {:req, req_tomb}
    assert req_tomb.questions["pay_opt"]["instructions"] =~ ":all_sources"

    assert {:ok, after_tomb, _} = PaymentPlanner.auto_pay(tomb_opt, pid, sources: :all_sources)
    assert after_tomb.players[pid].life == 23

    # 2. Optional X (has_x?: true) with Ancient Tomb + Mountain:
    # :auto covers X=1, while :all_sources covers X=1, 2, 3 (manual_only_values: [2, 3])
    {:ok, tomb_mtn_st, _} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{
          pid => %{
            battlefield: [
              %{card_def: basic_land("Mountain", "Mountain")},
              %{card_def: ancient_tomb()}
            ]
          },
          "seat2" => %{}
        },
        seed: 10
      })

    {:awaiting_input, ^pid, %{kind: :pay_optional_cost, options: %{has_x?: true}}, tomb_x_opt, _} =
      VM.run(
        tomb_mtn_st,
        {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
         %{if_paid: {:change_life, :gain, :controller, :x}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    tx_enriched =
      PaymentBounds.enrich_prompt(tomb_x_opt, pid, Projection.describe_prompt(tomb_x_opt, pid))

    txb = tx_enriched.payment_bounds
    assert txb.auto_reachable_values == [1]
    assert txb.all_reachable_values == [1, 2, 3]
    assert txb.manual_only_values == [2, 3]
    assert txb.definitely_unpayable? == false

    {_ans_tx, _trace_tx, _} =
      DecisionClient.answer_prompt(Projection.for_player(tomb_x_opt, pid), tx_enriched, [], ctx)

    assert_receive {:req, req_tx}

    assert req_tx.questions["optional_x"]["criteria"] |> Map.values() |> Enum.sort() == [
             "Decline payment",
             "Pay X = 1"
           ]

    assert req_tx.questions["optional_x"]["instructions"] =~ "2, 3"
    assert req_tx.questions["optional_x"]["instructions"] =~ ":all_sources"

    # Ancient Tomb ALONE on optional X: auto_payable? is false, manual_only? is true, definitely_unpayable? is false
    {:awaiting_input, ^pid, %{kind: :pay_optional_cost, options: %{has_x?: true}}, tomb_only_x, _} =
      VM.run(
        tomb_st,
        {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
         %{if_paid: {:change_life, :gain, :controller, :x}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    to_bounds =
      PaymentBounds.optional_x_bounds(
        tomb_only_x,
        pid,
        Projection.describe_prompt(tomb_only_x, pid)
      )

    assert to_bounds.auto_payable? == false
    assert to_bounds.all_sources_payable? == true
    assert to_bounds.manual_only? == true
    assert to_bounds.manual_only_values == [1, 2]
    assert to_bounds.definitely_unpayable? == false

    # 3. Optional Well on fixed AND optional-X costs: uncertainty preserved, never silently declined,
    # and auto_pay fails closed with {:error, {:unsure, :set_aside_sources}}
    {:ok, well_st, _} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{pid => %{battlefield: [%{card_def: optional_well()}]}, "seat2" => %{}},
        seed: 11
      })

    {:awaiting_input, ^pid, %{kind: :pay_optional_cost}, well_fixed, _} =
      VM.run(
        well_st,
        {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
         %{if_paid: {:change_life, :gain, :controller, 3}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    wf_enriched =
      PaymentBounds.enrich_prompt(well_fixed, pid, Projection.describe_prompt(well_fixed, pid))

    assert wf_enriched.payment_bounds.has_unknown? == true
    assert wf_enriched.payment_bounds.definitely_unpayable? == false
    assert PaymentBounds.definitely_unpayable?(wf_enriched.payment_bounds) == false

    {wf_ans, wf_trace, _} =
      DecisionClient.answer_prompt(Projection.for_player(well_fixed, pid), wf_enriched, [], ctx)

    assert wf_ans == true
    assert wf_trace != nil
    assert_receive {:req, req_wf}
    assert req_wf.questions["pay_opt"]["instructions"] =~ "unverified"

    assert {:error, {:unsure, :set_aside_sources}} =
             PaymentPlanner.auto_pay(well_fixed, pid, sources: :all_sources)

    {:awaiting_input, ^pid, %{kind: :pay_optional_cost, options: %{has_x?: true}}, well_x, _} =
      VM.run(
        well_st,
        {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
         %{if_paid: {:change_life, :gain, :controller, :x}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    wx_enriched =
      PaymentBounds.enrich_prompt(well_x, pid, Projection.describe_prompt(well_x, pid))

    assert wx_enriched.payment_bounds.has_unknown? == true
    assert wx_enriched.payment_bounds.definitely_unpayable? == false
    assert wx_enriched.payment_bounds.exact_max? == false

    {_wx_ans, wx_trace, _} =
      DecisionClient.answer_prompt(Projection.for_player(well_x, pid), wx_enriched, [], ctx)

    assert wx_trace != nil
    assert_receive {:req, req_wx}

    assert req_wx.questions["optional_x"]["criteria"] |> Map.values() |> Enum.sort() == [
             "Decline payment",
             "Pay X = 1 (unverified)"
           ]

    # 4. Restricted Angel Fountain on fixed optional cost -> proven unpayable -> auto-declines
    {:ok, restr_st, _} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{pid => %{battlefield: [%{card_def: angel_fountain()}]}, "seat2" => %{}},
        seed: 12
      })

    {:awaiting_input, ^pid, %{kind: :pay_optional_cost}, restr_opt, _} =
      VM.run(
        restr_st,
        {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
         %{if_paid: {:change_life, :gain, :controller, 3}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    ro_enriched =
      PaymentBounds.enrich_prompt(restr_opt, pid, Projection.describe_prompt(restr_opt, pid))

    assert ro_enriched.payment_bounds.definitely_unpayable? == true
    assert PaymentBounds.definitely_unpayable?(ro_enriched.payment_bounds) == true

    assert {false, nil, _} =
             DecisionClient.answer_prompt(
               Projection.for_player(restr_opt, pid),
               ro_enriched,
               [],
               ctx
             )

    refute_received {:req, _}

    # 5. Non-mana life optional cost: feasible at 20 life, proven unpayable at 1 life
    {:ok, life_base, _} =
      Engine.from_setup(%{
        turn_order: [pid, "seat2"],
        active_player_id: pid,
        step: :precombat_main,
        players: %{pid => %{}, "seat2" => %{}},
        seed: 13
      })

    {:awaiting_input, ^pid, %{kind: :pay_optional_cost}, life_opt, _} =
      VM.run(
        life_base,
        {:may_pay_cost, :controller, [{:pay_life, 2}],
         %{if_paid: {:change_life, :gain, :controller, 5}, if_not_paid: nil}},
        %{controller_id: pid, source_object_id: nil}
      )

    lb_ok =
      PaymentBounds.optional_cost_bounds(life_opt, pid, Projection.describe_prompt(life_opt, pid))

    assert lb_ok.payable? == true
    assert lb_ok.definitely_unpayable? == false

    low_life = put_in(life_opt.players[pid].life, 1)

    lb_bad =
      PaymentBounds.optional_cost_bounds(low_life, pid, Projection.describe_prompt(low_life, pid))

    assert lb_bad.payable? == false
    assert lb_bad.definitely_unpayable? == true
  end
end
