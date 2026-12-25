defmodule PremeAgents.ForcedDecisionsTest do
  @moduledoc """
  D7 Checkpoint 1.2 regression suite for forced decisions via P9
  `Projection.describe_prompt/2` and `Prompt.Choices.trivial_answer/1`,
  explicit `:none` respect, forced vs. strategic-shortcut separation,
  repeatable and non-repeatable `:choose_modes`, repeated `:choose_mana`,
  end-to-end `Recorder` + `DecisionClient` execution, and D6 `earlier_choices`
  ordering and hidden-choice invariance.
  """

  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    CardStore,
    Effects.VM,
    Engine,
    ManaCost,
    ModeSpec,
    Projection,
    TargetSpec
  }

  alias Preme.Deck.Pool
  alias PremeAgents.{DecisionClient, SmartPass}
  alias PremeAgents.Decks.Deck

  defp zero_cost do
    {:ok, zero} = ManaCost.parse("{0}")
    zero
  end

  defp modal_spell(name, mode_count, allow_repeat?, modes) do
    %CardDefinition{
      oracle_id: "d7-fd-#{name}",
      name: name,
      layout: "normal",
      types: [:sorcery],
      mana_cost: zero_cost(),
      mana_value: 0,
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          mode_count: mode_count,
          allow_repeat_modes?: allow_repeat?,
          modes: modes
        }
      ]
    }
  end

  defp gain_mode(id, amt) do
    %ModeSpec{
      id: id,
      label: "You gain #{amt} life.",
      targets: [],
      effect: {:change_life, :gain, :controller, amt}
    }
  end

  defp lose_mode(id, amt) do
    %ModeSpec{
      id: id,
      label: "Each opponent loses #{amt} life.",
      targets: [],
      effect: {:change_life, :lose, :each_opponent, amt}
    }
  end

  defp target_artifact_mode(id) do
    %ModeSpec{
      id: id,
      label: "Destroy target artifact.",
      targets: [%TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :artifact}]}}],
      effect: {:destroy, {:slot, :t1}}
    }
  end

  defp stub_scorer_picking(target_val) do
    parent = self()

    fn req ->
      offered = Enum.map(req.items || [], &elem(&1, 1))
      send(parent, {:offered_choices, req.kind, offered})

      {pick_k, _, _, _} =
        Enum.find(req.items || [], &(elem(&1, 1) == target_val)) ||
          raise "expected #{inspect(target_val)} in #{inspect(offered)}"

      [{qk, q}] = Map.to_list(req.questions)
      ks = Map.keys(q["criteria"])
      probs = Map.new(ks, &{&1, if(&1 == pick_k, do: 1.0, else: 0.0)})
      {:ok, %{qk => %{"choice" => pick_k, "probabilities" => probs}}}
    end
  end

  test "forced_prompt_answer respects explicit :none and separates strategic shortcuts from engine-forced answers" do
    # Explicit :none is respected even if the shape looks forced or shortcut-eligible.
    explicit_none_modes = %{
      kind: :choose_modes,
      trivial_answer: :none,
      options: %{legal_modes: [1, 2], min: 2, max: 2}
    }

    assert SmartPass.forced_prompt_answer(explicit_none_modes) == :none
    assert SmartPass.trivial_prompt_answer(explicit_none_modes) == :none

    explicit_ok = %{
      kind: :choose_modes,
      trivial_answer: {:ok, [1, 1, 1]},
      options: %{allow_repeat?: true, legal_modes: [1], min: 3, max: 3}
    }

    assert SmartPass.forced_prompt_answer(explicit_ok) == {:ok, [1, 1, 1]}

    # Strategic shortcuts (bottom-of-library, graveyard order, commuting triggers) are NOT engine-forced.
    bottom_prompt = %{
      kind: :order_library_cards,
      options: %{cards: [%{object_id: 1}, %{object_id: 2}], destination: :bottom_any_order}
    }

    assert SmartPass.forced_prompt_answer(bottom_prompt) == :none
    assert SmartPass.strategic_shortcut_answer(bottom_prompt) == {:ok, [1, 2]}
    assert SmartPass.trivial_prompt_answer(bottom_prompt) == {:ok, [1, 2]}
    assert SmartPass.trivial_prompt_answer(bottom_prompt, shortcuts?: false) == :none

    # Explicit :none on a shortcut-shaped prompt prevents trivial_prompt_answer from firing the shortcut.
    described_bottom = Map.put(bottom_prompt, :trivial_answer, :none)
    assert SmartPass.forced_prompt_answer(described_bottom) == :none
    assert SmartPass.trivial_prompt_answer(described_bottom) == :none
    assert SmartPass.strategic_shortcut_answer(described_bottom) == {:ok, [1, 2]}
  end

  test "repeatable modes (2 pick 2 real choice, 1 pick 3 forced) and non-repeatable modes execute cleanly via Engine.handle_action" do
    # 1. Two repeatable modes chosen twice -> real choice ([1, 1], [1, 2], [2, 2]).
    two_rep =
      modal_spell("Double Choice", 2, true, [gain_mode(1, 2), lose_mode(2, 3)])

    {:ok, st1, labels1} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{"seat1" => %{hand: [%{label: :sp, card_def: two_rep}]}, "seat2" => %{}}
      })

    sp1_oid = Projection.omniscient(st1).entity_to_object[labels1.sp]

    {:awaiting_input, "seat1", _raw_p, st1_p, _} =
      Engine.handle_action(st1, "seat1", {:cast_spell, sp1_oid, %{using: :normal}})

    desc1 = Projection.describe_prompt(st1_p, "seat1")
    assert desc1.trivial_answer == :none
    assert SmartPass.forced_prompt_answer(desc1) == :none
    assert SmartPass.trivial_prompt_answer(desc1) == :none
    assert SmartPass.strategic_shortcut_answer(desc1) == :none

    proj1 = Projection.for_player(st1_p, "seat1")
    ctx1 = DecisionClient.new_ctx(backend: :local, local_scorer: stub_scorer_picking([2, 2]))
    {ans1, trace1, _} = DecisionClient.answer_prompt(proj1, desc1, [], ctx1)
    assert ans1 == [2, 2]
    refute trace1.fallback?
    assert_received {:offered_choices, :modes, offered1}
    assert Enum.sort(offered1) == [[1, 1], [1, 2], [2, 2]]

    {:ok, st1_cast, _} = Engine.handle_action(st1_p, "seat1", {:respond, desc1.id, ans1})
    {:ok, st1_p1, _} = Engine.handle_action(st1_cast, "seat1", :pass_priority)
    {:ok, st1_done, _} = Engine.handle_action(st1_p1, "seat2", :pass_priority)
    # Choosing mode 2 twice deals 3 + 3 = 6 life loss to seat2 (20 -> 14).
    assert Projection.for_player(st1_done, "seat1").players["seat2"].life == 14

    # 2. One legal repeatable mode chosen three times -> forced [1, 1, 1].
    one_rep =
      modal_spell("Triple Forced", 3, true, [
        lose_mode(1, 2),
        target_artifact_mode(2),
        target_artifact_mode(3)
      ])

    {:ok, st2, labels2} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{"seat1" => %{hand: [%{label: :sp, card_def: one_rep}]}, "seat2" => %{}}
      })

    sp2_oid = Projection.omniscient(st2).entity_to_object[labels2.sp]

    {:awaiting_input, "seat1", _raw_p2, st2_p, _} =
      Engine.handle_action(st2, "seat1", {:cast_spell, sp2_oid, %{using: :normal}})

    desc2 = Projection.describe_prompt(st2_p, "seat1")
    assert desc2.trivial_answer == {:ok, [1, 1, 1]}
    assert SmartPass.forced_prompt_answer(desc2) == {:ok, [1, 1, 1]}

    {:ok, st2_cast, _} = Engine.handle_action(st2_p, "seat1", {:respond, desc2.id, [1, 1, 1]})
    {:ok, st2_p1, _} = Engine.handle_action(st2_cast, "seat1", :pass_priority)
    {:ok, st2_done, _} = Engine.handle_action(st2_p1, "seat2", :pass_priority)
    # 3x lose 2 life -> seat2 goes 20 -> 14.
    assert Projection.for_player(st2_done, "seat1").players["seat2"].life == 14

    # 3. Non-repeatable forced (2 legal, pick 2) vs real choice (3 legal, pick 2).
    non_rep_forced =
      modal_spell("Fixed Two", 2, false, [
        gain_mode(1, 1),
        lose_mode(2, 2),
        target_artifact_mode(3)
      ])

    {:ok, st3, labels3} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{"seat1" => %{hand: [%{label: :sp, card_def: non_rep_forced}]}, "seat2" => %{}}
      })

    sp3_oid = Projection.omniscient(st3).entity_to_object[labels3.sp]

    {:awaiting_input, "seat1", _, st3_p, _} =
      Engine.handle_action(st3, "seat1", {:cast_spell, sp3_oid, %{using: :normal}})

    desc3 = Projection.describe_prompt(st3_p, "seat1")
    assert desc3.trivial_answer == {:ok, [1, 2]}
    assert SmartPass.forced_prompt_answer(desc3) == {:ok, [1, 2]}
    assert {:ok, _, _} = Engine.handle_action(st3_p, "seat1", {:respond, desc3.id, [1, 2]})

    non_rep_choice =
      modal_spell("Pick Two Of Three", 2, false, [
        gain_mode(1, 1),
        lose_mode(2, 2),
        lose_mode(3, 4)
      ])

    {:ok, st4, labels4} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{"seat1" => %{hand: [%{label: :sp, card_def: non_rep_choice}]}, "seat2" => %{}}
      })

    sp4_oid = Projection.omniscient(st4).entity_to_object[labels4.sp]

    {:awaiting_input, "seat1", _, st4_p, _} =
      Engine.handle_action(st4, "seat1", {:cast_spell, sp4_oid, %{using: :normal}})

    desc4 = Projection.describe_prompt(st4_p, "seat1")
    assert desc4.trivial_answer == :none
    assert SmartPass.forced_prompt_answer(desc4) == :none

    proj4 = Projection.for_player(st4_p, "seat1")
    ctx4 = DecisionClient.new_ctx(backend: :local, local_scorer: stub_scorer_picking([2, 3]))
    {ans4, trace4, _} = DecisionClient.answer_prompt(proj4, desc4, [], ctx4)
    assert ans4 == [2, 3]
    refute trace4.fallback?
    assert_received {:offered_choices, :modes, offered4}
    assert Enum.sort(offered4) == [[1, 2], [1, 3], [2, 3]]
    assert {:ok, _, _} = Engine.handle_action(st4_p, "seat1", {:respond, desc4.id, ans4})
  end

  test "repeated mana picks (forced 1-color combo and real 2-color combo) execute through Engine.handle_action" do
    mono_source = %CardDefinition{
      oracle_id: "d7-mono-mana",
      name: "Triple Red Basin",
      layout: "normal",
      types: [:artifact],
      mana_cost: zero_cost(),
      mana_value: 0,
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana_choice, [:R], 3, %{any_combination?: true}},
          text: "{T}: Add three mana in any combination of {R}."
        }
      ]
    }

    dual_source = %CardDefinition{
      oracle_id: "d7-dual-mana",
      name: "Dual Basin",
      layout: "normal",
      types: [:artifact],
      mana_cost: zero_cost(),
      mana_value: 0,
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana_choice, [:R, :G], 2, %{any_combination?: true}},
          text: "{T}: Add two mana in any combination of {R} and/or {G}."
        }
      ]
    }

    {:ok, st_m, labels_m} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{
          "seat1" => %{
            battlefield: [
              %{label: :mono, card_def: mono_source},
              %{label: :dual, card_def: dual_source}
            ]
          },
          "seat2" => %{}
        }
      })

    mono_oid = Projection.omniscient(st_m).entity_to_object[labels_m.mono]
    dual_oid = Projection.omniscient(st_m).entity_to_object[labels_m.dual]

    # 1. Forced repeated mana pick (1 allowed color, amount 3) -> {:ok, [:R, :R, :R]}.
    case Engine.handle_action(st_m, "seat1", {:activate_mana_ability, mono_oid, {:line, 1}}) do
      {:awaiting_input, "seat1", _, st_mono_p, _} ->
        desc_mono = Projection.describe_prompt(st_mono_p, "seat1")
        assert desc_mono.trivial_answer == {:ok, [:R, :R, :R]}
        assert SmartPass.forced_prompt_answer(desc_mono) == {:ok, [:R, :R, :R]}

        {:ok, st_mono_done, _} =
          Engine.handle_action(st_mono_p, "seat1", {:respond, desc_mono.id, [:R, :R, :R]})

        assert Projection.for_player(st_mono_done, "seat1").players["seat1"].mana_pool == %{R: 3}

      {:ok, st_mono_done, _} ->
        # Engine itself auto-resolved single-color choice immediately.
        assert Projection.for_player(st_mono_done, "seat1").players["seat1"].mana_pool == %{R: 3}
    end

    # 2. Real repeated mana choice (2 allowed colors, amount 2) -> [:R, :R], [:R, :G], [:G, :G].
    {:awaiting_input, "seat1", _, st_dual_p, _} =
      Engine.handle_action(st_m, "seat1", {:activate_mana_ability, dual_oid, {:line, 1}})

    desc_dual = Projection.describe_prompt(st_dual_p, "seat1")
    assert desc_dual.trivial_answer == :none
    assert SmartPass.forced_prompt_answer(desc_dual) == :none

    proj_dual = Projection.for_player(st_dual_p, "seat1")

    ctx_dual =
      DecisionClient.new_ctx(backend: :local, local_scorer: stub_scorer_picking([:R, :G]))

    {ans_dual, trace_dual, _} = DecisionClient.answer_prompt(proj_dual, desc_dual, [], ctx_dual)
    assert ans_dual == [:R, :G]
    refute trace_dual.fallback?
    assert_received {:offered_choices, :choose_mana, offered_mana}
    assert Enum.sort(offered_mana) == [[:G, :G], [:R, :G], [:R, :R]]

    {:ok, st_dual_done, _} =
      Engine.handle_action(st_dual_p, "seat1", {:respond, desc_dual.id, ans_dual})

    assert Projection.for_player(st_dual_done, "seat1").players["seat1"].mana_pool == %{
             R: 1,
             G: 1
           }
  end

  test "Recorder routes 2 repeatable modes (real choice) to stubbed DecisionClient and auto-answers 1 repeatable mode x3" do
    land = %CardDefinition{
      oracle_id: "d7-rec-land",
      name: "Plain Field",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Plains"],
      supported?: true
    }

    rep_reals =
      for i <- 1..5 do
        modal_spell("Twin Bolt #{i}", 2, true, [gain_mode(1, 1), lose_mode(2, 4)])
      end

    rep_forceds =
      for i <- 1..5 do
        modal_spell("Triple Ping #{i}", 3, true, [
          lose_mode(1, 3),
          target_artifact_mode(2),
          target_artifact_mode(3)
        ])
      end

    store = CardStore.new([land | rep_reals ++ rep_forceds])
    pool = Pool.from_supported(store)

    d1 = %Deck{
      id: "d7-rep-modes",
      name: "Repeatable Modes",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [%{card: land.name, count: 20}] ++
          Enum.map(rep_reals, &%{card: &1.name, count: 4}) ++
          Enum.map(rep_forceds, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    d2 = %Deck{
      id: "d7-lands",
      name: "Lands",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: [%{card: land.name, count: 60}],
      total_cards: 60
    }

    parent = self()

    scorer = fn req ->
      if req.kind == :modes do
        send(parent, {:mode_req, Enum.map(req.items || [], &elem(&1, 1))})
      end

      answers =
        Map.new(req.questions, fn {qk, q} ->
          ans =
            case {q["type"], req.kind} do
              {"noul", _} ->
                %{"noul" => 0.99}

              {"choice", :modes} ->
                {k, _, _, _} =
                  Enum.find(req.items, &(elem(&1, 1) == [2, 2])) || hd(req.items)

                %{
                  "probabilities" =>
                    Map.new(q["criteria"], fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)
                }

              {"choice", :priority} ->
                pick =
                  Enum.find(req.items, fn {_, _, api, _} -> api =~ "Triple Ping" end) ||
                    Enum.find(req.items, fn {_, _, api, _} -> api =~ "Twin Bolt" end) ||
                    Enum.find(req.items, fn {_, v, _, _} -> v == :pass_priority end) ||
                    hd(req.items)

                k = elem(pick, 0)

                %{
                  "probabilities" =>
                    Map.new(q["criteria"], fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)
                }

              {"choice", _} ->
                k = q["criteria"] |> Map.keys() |> Enum.sort() |> hd()

                %{
                  "probabilities" =>
                    Map.new(q["criteria"], fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)
                }
            end

          {qk, ans}
        end)

      {:ok, answers}
    end

    {:ok, replay, diag} =
      PremeAgents.record_with_diagnostics(
        d1,
        d2,
        seed: 12,
        max_turns: 10,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat2_backend: :heuristic,
        seat1_client_opts: [local_scorer: scorer]
      )

    assert replay.result.outcome == "win"
    assert replay.result.winner_player_id == "seat1"
    assert replay.result.seat_stats["seat1"].fallbacks == 0
    assert diag.findings == []
    assert diag.substitutions == 0

    # Twin Bolt's 2 repeatable modes reached DecisionClient with all 3 options and chose [2, 2].
    assert_received {:mode_req, offered}
    assert Enum.sort(offered) == [[1, 1], [1, 2], [2, 2]]

    assert Enum.any?(
             diag.attempts,
             &match?(%{source: :policy, action: {:respond, _, [2, 2]}}, &1)
           )

    # Triple Ping's single legal repeatable mode x3 was auto-answered as forced [1, 1, 1] without calling DecisionClient.
    assert Enum.any?(
             diag.attempts,
             &match?(%{source: :auto_prompt, action: {:respond, _, [1, 1, 1]}}, &1)
           )
  end

  test "Projection.describe_prompt preserves public earlier_choices in order and D6 hidden-choice invariance" do
    card_fn = fn name ->
      %CardDefinition{
        oracle_id: "d7-ep-#{name}",
        name: name,
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        supported?: true
      }
    end

    make_state = fn tag ->
      {:ok, st, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 5,
          players: %{
            alice: %{
              battlefield: [%{card_def: card_fn.("AliceBear")}],
              hand: [%{card_def: card_fn.("AliceSecret#{tag}")}]
            },
            bob: %{
              battlefield: [%{card_def: card_fn.("BobBear")}],
              hand: [%{card_def: card_fn.("BobSecret#{tag}")}]
            },
            carol: %{
              battlefield: [%{card_def: card_fn.("CarolBear")}],
              hand: [%{card_def: card_fn.("CarolSecret")}]
            }
          }
        })

      st
    end

    op = {:may, :each_player, {:change_life, :gain, :controller, 2}}

    run_to_carol = fn st0 ->
      {:awaiting_input, :alice, p_a, st_a, _} = VM.run(st0, op, %{controller_id: :alice})

      {:awaiting_input, :bob, p_b, st_b, _} =
        Engine.handle_action(st_a, :alice, {:respond, p_a.id, true})

      {:awaiting_input, :carol, _p_c, st_c, _} =
        Engine.handle_action(st_b, :bob, {:respond, p_b.id, false})

      st_c
    end

    st_c1 = run_to_carol.(make_state.("A"))
    st_c2 = run_to_carol.(make_state.("B"))

    desc1 = Projection.describe_prompt(st_c1, :carol)
    desc2 = Projection.describe_prompt(st_c2, :carol)
    assert desc1 == desc2
    assert desc1.trivial_answer == :none
    assert SmartPass.forced_prompt_answer(desc1) == :none

    assert desc1.options.earlier_choices == [
             %{player_id: :alice, choice: true},
             %{player_id: :bob, choice: false}
           ]

    scorer = fn req ->
      [{qk, _}] = Map.to_list(req.questions)
      {:ok, %{qk => %{"noul" => 0.8}}}
    end

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: scorer)

    {ans1, tr1, _} =
      DecisionClient.answer_prompt(Projection.for_player(st_c1, :carol), desc1, [], ctx)

    {ans2, tr2, _} =
      DecisionClient.answer_prompt(Projection.for_player(st_c2, :carol), desc2, [], ctx)

    assert ans1 == ans2
    assert hd(tr1.prompt_requests).observation == hd(tr2.prompt_requests).observation

    assert hd(tr1.prompt_requests).observation =~
             "EARLIER PUBLIC CHOICES:\n  alice: yes\n  bob: no"
  end
end
