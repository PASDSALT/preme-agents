defmodule PremeAgents.CombatSymmetryTest do
  @moduledoc """
  D7 Checkpoint 1.1 regression suite for visible attachment symmetry,
  granted-ability exchangeability, and offered combat/target plans.
  """

  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Combat,
    CombatState,
    ContinuousEffect,
    Engine,
    ManaCost,
    Projection
  }

  alias Preme.Playtest.StateFormatter
  alias PremeAgents.{ActionDedup, CoordinatedDecision, DecisionClient}

  defp zero_cost do
    {:ok, zero} = ManaCost.parse("{0}")
    zero
  end

  defp creature(name, opts \\ []) do
    %CardDefinition{
      oracle_id: "d7-cs-#{name}",
      name: name,
      layout: "normal",
      types: [:creature],
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      colors: Keyword.get(opts, :colors, [:green]),
      mana_cost: Keyword.get(opts, :mana_cost, zero_cost()),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      supported?: true,
      abilities: Keyword.get(opts, :abilities, [])
    }
  end

  defp equipment(name, abilities \\ []) do
    %CardDefinition{
      oracle_id: "d7-cs-eq-#{name}",
      name: name,
      layout: "normal",
      types: [:artifact],
      subtypes: ["Equipment"],
      colors: [],
      mana_cost: zero_cost(),
      mana_value: 0,
      supported?: true,
      abilities: abilities
    }
  end

  defp aura(name, abilities) do
    %CardDefinition{
      oracle_id: "d7-cs-aura-#{name}",
      name: name,
      layout: "normal",
      types: [:enchantment],
      subtypes: ["Aura"],
      colors: [:white],
      mana_cost: zero_cost(),
      mana_value: 0,
      supported?: true,
      abilities: abilities
    }
  end

  defp bf_oids(state, controller, name) do
    state.zones.battlefield
    |> Enum.filter(fn oid ->
      o = state.objects[oid]
      o.controller_id == controller and o.base.name == name
    end)
    |> Enum.sort()
  end

  defp combat_groups(proj, ids) do
    by_id = StateFormatter.index_objects(proj)
    ctx = ActionDedup.equivalence_context(proj, combat_individuals?: false)

    ids
    |> Enum.group_by(&ActionDedup.object_equivalence_key(Map.get(by_id, &1), &1, ctx))
    |> Map.values()
    |> Enum.map(&Enum.sort/1)
    |> Enum.sort()
  end

  defp scorer_picking(target_plan) do
    parent = self()

    fn req ->
      offered = Enum.map(req.items, fn {_k, val, _api, _pretty} -> val end)
      send(parent, {:offered_plans, offered})

      {pick_k, _, _, _} =
        Enum.find(req.items, fn {_k, val, _api, _pretty} -> val == target_plan end) ||
          raise "expected plan #{inspect(target_plan)} in offered #{inspect(offered)}"

      [{qk, q}] = Map.to_list(req.questions)
      ks = Map.keys(q["criteria"])
      probs = Map.new(ks, &{&1, if(&1 == pick_k, do: 1.0, else: 0.0)})
      {:ok, %{qk => %{"choice" => pick_k, "probabilities" => probs}}}
    end
  end

  test "same-named Equipment with 2 vs 0 charge counters preserves distinct attack, block, target, and card choices" do
    bear = creature("Bear")
    blade = equipment("Charge Blade")
    opp_wolf = creature("Opp Wolf", power: 1, toughness: 1)

    {:ok, st0, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :declare_attackers,
        seed: 6,
        players: %{
          "seat1" => %{
            battlefield: [
              %{card_def: bear},
              %{card_def: bear},
              %{card_def: blade},
              %{card_def: blade}
            ]
          },
          "seat2" => %{battlefield: [%{card_def: opp_wolf}]}
        }
      })

    [d1, d2] = bf_oids(st0, "seat1", "Bear")
    [eq1, eq2] = bf_oids(st0, "seat1", "Charge Blade")
    [opp_id] = bf_oids(st0, "seat2", "Opp Wolf")

    st =
      st0
      |> put_in([Access.key(:objects), eq1, Access.key(:attached_to)], d1)
      |> put_in([Access.key(:objects), eq1, Access.key(:counters)], %{"charge" => 2})
      |> put_in([Access.key(:objects), eq2, Access.key(:attached_to)], d2)

    proj = Projection.for_player(st, "seat1")

    # 1. attachments_by_host compares visible attachment state, not names only.
    att_map = ActionDedup.attachments_by_host(proj)
    assert att_map[d1] != att_map[d2]

    by_id = StateFormatter.index_objects(proj)

    assert ActionDedup.object_equivalence_key(by_id[d1], d1, att_map) !=
             ActionDedup.object_equivalence_key(by_id[d2], d2, att_map)

    assert combat_groups(proj, [d1, d2]) == [[d1], [d2]]

    # 2. Single-target attack plans preserve BOTH %{d1 => seat2} and %{d2 => seat2}.
    target = {:player, "seat2"}

    {:joint, atk_items} =
      CoordinatedDecision.plan_attackers(proj, [d1, d2], [target], fn _, _ -> "seat2" end)

    atk_plans = Enum.map(atk_items, &elem(&1, 0))
    assert length(atk_plans) == 4
    assert %{d1 => target} in atk_plans
    assert %{d2 => target} in atk_plans
    assert %{} in atk_plans
    assert %{d1 => target, d2 => target} in atk_plans

    # 3. Multi-target attack plans also keep d1 and d2 distinct (3 * 3 = 9 plans).
    pw_tgt = {:object, 999}

    {:joint, multi_items} =
      CoordinatedDecision.plan_attackers(proj, [d1, d2], [target, pw_tgt], fn t, _ ->
        inspect(t)
      end)

    multi_plans = Enum.map(multi_items, &elem(&1, 0))
    assert length(multi_plans) == 9
    assert %{d2 => target} in multi_plans
    assert %{d1 => pw_tgt, d2 => target} in multi_plans

    # 4. Stubbed DecisionClient receives %{d2 => target} and actually selects it.
    atk_prompt = %{
      id: 1,
      kind: :declare_attackers,
      message: "Declare attackers",
      options: %{candidates: [d1, d2], valid_targets: [target]}
    }

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: scorer_picking(%{d2 => target}))
    {chosen_atk, atk_trace, _} = DecisionClient.answer_prompt(proj, atk_prompt, [], ctx)
    assert chosen_atk == %{d2 => target}
    refute atk_trace.fallback?
    assert_received {:offered_plans, offered_atks}
    assert %{d1 => target} in offered_atks
    assert %{d2 => target} in offered_atks

    # 5. Projection-only estimate_blockers preserves BOTH single-block plans %{d1 => [opp]} and %{d2 => [opp]}.
    {:joint, est_blk_items} = CoordinatedDecision.plan_blockers(proj, [d1, d2], [opp_id])
    est_blk_plans = Enum.map(est_blk_items, &elem(&1, 0))
    assert %{d1 => [opp_id]} in est_blk_plans
    assert %{d2 => [opp_id]} in est_blk_plans

    # 6. Live engine combat offer for declare_blockers preserves both and accepts the selected plan.
    combat = %CombatState{
      attacker_defenders: %{opp_id => "seat1"},
      attackers: %{opp_id => {:player, "seat1"}},
      attackers_declared?: true
    }

    {:awaiting_input, "seat1", _p, st_blk, _} =
      Combat.enter_declare_blockers(
        %{
          st
          | active_player_id: "seat2",
            combat: combat,
            phase: :combat,
            step: :declare_blockers
        },
        []
      )

    blk_proj = Projection.for_player(st_blk, "seat1")
    blk_prompt = Projection.describe_prompt(st_blk, "seat1")

    blk_ctx =
      DecisionClient.new_ctx(backend: :local, local_scorer: scorer_picking(%{d2 => [opp_id]}))

    {chosen_blk, blk_trace, _} = DecisionClient.answer_prompt(blk_proj, blk_prompt, [], blk_ctx)
    assert chosen_blk == %{d2 => [opp_id]}
    refute blk_trace.fallback?

    assert {:ok, _, _} =
             Engine.handle_action(st_blk, "seat1", {:respond, blk_prompt.id, chosen_blk})

    # 7. Target and card deduplication also preserve both Bears.
    assert ActionDedup.dedup_targets([{:object, d1}, {:object, d2}], proj) == [
             {{:object, d1}, 1},
             {{:object, d2}, 1}
           ]

    assert length(ActionDedup.dedup_cards([by_id[d1], by_id[d2]], proj)) == 2
  end

  test "equal attachments merge while multiplicity, tapping, and different granted abilities stay distinct" do
    bear = creature("Bear")
    blade = equipment("Charge Blade")

    blessing =
      aura("Blessing", [
        %{
          id: {:line, 1},
          line: 1,
          kind: :static,
          filter: :attached,
          modifications: [layer7c: {:modify_pt, {1, 1}}, layer6: {:grant_keyword, :vigilance}],
          source_zones: [:battlefield]
        }
      ])

    # 1. Equal keyword-granting Auras attached to two identical Bears -> merge (3 attack plans).
    {:ok, st_eq_aura, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :declare_attackers,
        seed: 1,
        players: %{
          "seat1" => %{
            battlefield: [
              %{card_def: bear},
              %{card_def: bear},
              %{card_def: blessing},
              %{card_def: blessing}
            ]
          },
          "seat2" => %{}
        }
      })

    [c1, c2] = bf_oids(st_eq_aura, "seat1", "Bear")
    [a1, a2] = bf_oids(st_eq_aura, "seat1", "Blessing")

    st_eq_aura =
      st_eq_aura
      |> put_in([Access.key(:objects), a1, Access.key(:attached_to)], c1)
      |> put_in([Access.key(:objects), a2, Access.key(:attached_to)], c2)

    proj_aura = Projection.for_player(st_eq_aura, "seat1")

    assert ActionDedup.attachments_by_host(proj_aura)[c1] ==
             ActionDedup.attachments_by_host(proj_aura)[c2]

    assert combat_groups(proj_aura, [c1, c2]) == [[c1, c2]]

    {:joint, aura_plans} =
      CoordinatedDecision.plan_attackers(proj_aura, [c1, c2], [{:player, "seat2"}], fn _, _ ->
        "seat2"
      end)

    assert length(aura_plans) == 3

    # 2. Multiplicity: 2 identical Charge Blades on one Bear vs 1 Charge Blade on the other -> split.
    {:ok, st_mult, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :declare_attackers,
        seed: 2,
        players: %{
          "seat1" => %{
            battlefield: [
              %{card_def: bear},
              %{card_def: bear},
              %{card_def: blade},
              %{card_def: blade},
              %{card_def: blade}
            ]
          },
          "seat2" => %{}
        }
      })

    [m1, m2] = bf_oids(st_mult, "seat1", "Bear")
    [eb1, eb2, eb3] = bf_oids(st_mult, "seat1", "Charge Blade")

    st_mult =
      st_mult
      |> put_in([Access.key(:objects), eb1, Access.key(:attached_to)], m1)
      |> put_in([Access.key(:objects), eb2, Access.key(:attached_to)], m1)
      |> put_in([Access.key(:objects), eb3, Access.key(:attached_to)], m2)

    proj_mult = Projection.for_player(st_mult, "seat1")
    assert length(ActionDedup.attachments_by_host(proj_mult)[m1]) == 2
    assert length(ActionDedup.attachments_by_host(proj_mult)[m2]) == 1
    assert combat_groups(proj_mult, [m1, m2]) == [[m1], [m2]]

    # 3. Tapped vs untapped identical Equipment -> split.
    {:ok, st_tap, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :declare_attackers,
        seed: 3,
        players: %{
          "seat1" => %{
            battlefield: [
              %{card_def: bear},
              %{card_def: bear},
              %{card_def: blade},
              %{card_def: blade}
            ]
          },
          "seat2" => %{}
        }
      })

    [t1, t2] = bf_oids(st_tap, "seat1", "Bear")
    [et1, et2] = bf_oids(st_tap, "seat1", "Charge Blade")

    st_tap =
      st_tap
      |> put_in([Access.key(:objects), et1, Access.key(:attached_to)], t1)
      |> put_in([Access.key(:objects), et1, Access.key(:tapped?)], true)
      |> put_in([Access.key(:objects), et2, Access.key(:attached_to)], t2)

    proj_tap = Projection.for_player(st_tap, "seat1")

    assert ActionDedup.attachments_by_host(proj_tap)[t1] !=
             ActionDedup.attachments_by_host(proj_tap)[t2]

    assert combat_groups(proj_tap, [t1, t2]) == [[t1], [t2]]

    # 4. Different granted ability on one attachment (or on one host) -> split.
    draw_ab = %{
      kind: :activated,
      cost: [:tap],
      targets: [],
      effect: {:draw_cards, :controller, 1},
      source_zones: [:battlefield],
      text: "{T}: Draw a card."
    }

    st_att_grant =
      st_tap
      |> put_in([Access.key(:objects), et1, Access.key(:tapped?)], false)
      |> Map.update!(:continuous_effects, fn effs ->
        [
          %ContinuousEffect{
            id: 701,
            source_object_id: et1,
            controller_id: "seat1",
            duration: :until_end_of_turn,
            affected_object_ids: MapSet.new([et1]),
            modifications: [layer6: {:grant_ability, draw_ab}],
            timestamp: 701
          }
          | effs
        ]
      end)

    proj_att_grant = Projection.for_player(st_att_grant, "seat1")

    assert ActionDedup.attachments_by_host(proj_att_grant)[t1] !=
             ActionDedup.attachments_by_host(proj_att_grant)[t2]

    assert combat_groups(proj_att_grant, [t1, t2]) == [[t1], [t2]]

    # 5. Granted ability multiplicity on host (2 copies vs 1 copy) -> split.
    st_host_mult =
      st_tap
      |> put_in([Access.key(:objects), et1, Access.key(:tapped?)], false)
      |> Map.update!(:continuous_effects, fn effs ->
        [
          %ContinuousEffect{
            id: 710,
            source_object_id: t1,
            controller_id: "seat1",
            duration: :until_end_of_turn,
            affected_object_ids: MapSet.new([t1, t2]),
            modifications: [layer6: {:grant_ability, draw_ab}],
            timestamp: 710
          },
          %ContinuousEffect{
            id: 711,
            source_object_id: t1,
            controller_id: "seat1",
            duration: :until_end_of_turn,
            affected_object_ids: MapSet.new([t1]),
            modifications: [layer6: {:grant_ability, draw_ab}],
            timestamp: 711
          }
          | effs
        ]
      end)

    proj_host_mult = Projection.for_player(st_host_mult, "seat1")
    assert combat_groups(proj_host_mult, [t1, t2]) == [[t1], [t2]]
  end

  test "reciprocal Layer 6 keyword and activated ability grants merge cleanly while preserving order and ID permutation invariance" do
    granted_draw = %{
      kind: :activated,
      cost: [:tap],
      targets: [],
      effect: {:draw_cards, :controller, 1},
      source_zones: [:battlefield],
      text: "{T}: Draw a card."
    }

    vigilant_lord =
      creature("Vigilant Lord",
        subtypes: ["Goblin"],
        colors: [:red],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]},
          %{
            id: {:line, 2},
            line: 2,
            kind: :static,
            text: "Other Goblins get +1/+1 and vigilance.",
            filter:
              {:and,
               [:other, :permanent, {:type, :creature}, {:subtype, "Goblin"}, {:controller, :you}]},
            modifications: [layer7c: {:modify_pt, {1, 1}}, layer6: {:grant_keyword, :vigilance}],
            source_zones: [:battlefield]
          },
          %{
            id: {:line, 3},
            line: 3,
            kind: :static,
            text: "Other Goblins have \"{T}: Draw a card.\"",
            filter:
              {:and,
               [:other, :permanent, {:type, :creature}, {:subtype, "Goblin"}, {:controller, :you}]},
            modifications: [layer6: {:grant_ability, granted_draw}],
            source_zones: [:battlefield]
          }
        ]
      )

    {:ok, st, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :declare_attackers,
        seed: 2,
        players: %{
          "seat1" => %{battlefield: [%{card_def: vigilant_lord}, %{card_def: vigilant_lord}]},
          "seat2" => %{}
        }
      })

    [v1, v2] = bf_oids(st, "seat1", "Vigilant Lord")
    proj = Projection.for_player(st, "seat1")

    assert combat_groups(proj, [v1, v2]) == [[v1, v2]]

    {:joint, atk_items} =
      CoordinatedDecision.plan_attackers(proj, [v1, v2], [{:player, "seat2"}], fn _, _ ->
        "seat2"
      end)

    assert length(atk_items) == 3

    # Order and ID permutation invariance: reverse battlefield order and swap IDs (v1 <-> v2).
    swap_id = fn
      ^v1 -> v2
      ^v2 -> v1
      other -> other
    end

    swapped_bf =
      proj.battlefield
      |> Enum.reverse()
      |> Enum.map(fn obj ->
        %{
          obj
          | object_id: swap_id.(obj.object_id),
            abilities:
              obj.abilities
              |> Enum.reverse()
              |> Enum.map(fn ab ->
                case ab.id do
                  {tag, {:static, src, line_id}, idx} ->
                    %{ab | id: {tag, {:static, swap_id.(src), line_id}, idx}}

                  _ ->
                    ab
                end
              end)
        }
      end)

    perm_proj = %{proj | battlefield: swapped_bf}
    assert combat_groups(perm_proj, [v2, v1]) == [[v1, v2]]

    {:joint, perm_atk_items} =
      CoordinatedDecision.plan_attackers(perm_proj, [v2, v1], [{:player, "seat2"}], fn _, _ ->
        "seat2"
      end)

    assert length(perm_atk_items) == 3

    # Activating the reciprocally granted draw ability also deduplicates across the two Lords.
    [ab1] =
      Enum.filter(
        Enum.find(proj.battlefield, &(&1.object_id == v1)).abilities,
        &(&1.kind == :activated)
      )

    [ab2] =
      Enum.filter(
        Enum.find(proj.battlefield, &(&1.object_id == v2)).abilities,
        &(&1.kind == :activated)
      )

    deduped_acts =
      ActionDedup.dedup_legal_actions(
        [:pass_priority, {:activate_ability, v1, ab1.id}, {:activate_ability, v2, ab2.id}],
        proj,
        fn act, _ -> inspect(act) end
      )

    assert length(deduped_acts) == 2
  end

  test "hidden identities stay individual and never leak hidden state, and stack-referenced attachments keep their host individual" do
    bear = creature("Bear")
    blade = equipment("Charge Blade")

    # 1. Stack-referenced attachment keeps its host distinct even when both attachments look identical.
    {:ok, st_ref, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :declare_attackers,
        seed: 7,
        players: %{
          "seat1" => %{
            battlefield: [
              %{card_def: bear},
              %{card_def: bear},
              %{card_def: blade},
              %{card_def: blade}
            ]
          },
          "seat2" => %{}
        }
      })

    [h1, h2] = bf_oids(st_ref, "seat1", "Bear")
    [e1, e2] = bf_oids(st_ref, "seat1", "Charge Blade")

    st_ref =
      st_ref
      |> put_in([Access.key(:objects), e1, Access.key(:attached_to)], h1)
      |> put_in([Access.key(:objects), e2, Access.key(:attached_to)], h2)

    proj_ref =
      st_ref
      |> Projection.for_player("seat1")
      |> Map.put(:stack, [
        %{
          object_id: 900,
          name: "Disenchant",
          zone: :stack,
          controller_id: "seat2",
          stack_info: %{
            kind: :spell,
            targets: [%{kind: :object, object_id: e1, name: "Charge Blade", hidden?: false}]
          }
        }
      ])

    assert ActionDedup.attachments_by_host(proj_ref)[h1] !=
             ActionDedup.attachments_by_host(proj_ref)[h2]

    assert combat_groups(proj_ref, [h1, h2]) == [[h1], [h2]]
    assert length(ActionDedup.dedup_targets([{:object, h1}, {:object, h2}], proj_ref)) == 2

    # 2. Hidden face-down permanents remain individual without ever reading hidden state.
    hidden_a = creature("Secret A", power: 5, toughness: 5)
    hidden_b = creature("Secret B", power: 1, toughness: 1)

    build_fd = fn c1, c2 ->
      {:ok, st_fd, _} =
        Engine.from_setup(%{
          turn_order: ["seat1", "seat2"],
          active_player_id: "seat1",
          step: :declare_attackers,
          seed: 9,
          players: %{
            "seat1" => %{},
            "seat2" => %{battlefield: [%{card_def: c1}, %{card_def: c2}]}
          }
        })

      [o1, o2] = Enum.sort(st_fd.zones.battlefield)

      st_fd =
        st_fd
        |> put_in([Access.key(:objects), o1, Access.key(:face_down?)], true)
        |> put_in([Access.key(:objects), o2, Access.key(:face_down?)], true)

      {st_fd, o1, o2}
    end

    {st_fd_1, o1, o2} = build_fd.(hidden_a, hidden_b)
    {st_fd_2, ^o1, ^o2} = build_fd.(hidden_b, hidden_a)

    # Opponent (seat1) sees byte-identical projections and identical individual keys when seat2's hidden cards swap.
    p1 = Projection.for_player(st_fd_1, "seat1")
    p2 = Projection.for_player(st_fd_2, "seat1")
    assert p1 == p2
    assert combat_groups(p1, [o1, o2]) == [[o1], [o2]]
    assert combat_groups(p2, [o1, o2]) == [[o1], [o2]]

    assert ActionDedup.dedup_targets([{:object, o1}, {:object, o2}], p1) ==
             ActionDedup.dedup_targets([{:object, o1}, {:object, o2}], p2)
  end
end
