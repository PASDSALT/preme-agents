defmodule PremeAgents.BroadcastIsolationTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, Engine, Events, ManaCost, Projection}
  alias PremeAgents.{BroadcastProjection, DecisionClient, Demo, ModelContext, SmartPass}
  alias PremeAgents.Replay.Codec

  defp card(name, opts) do
    mana_cost = Keyword.get(opts, :mana_cost)

    %CardDefinition{
      oracle_id: "d7-bc-" <> String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-")),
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

  defp mountain do
    card("Mountain", supertypes: [:basic], types: [:land], subtypes: ["Mountain"])
  end

  defp morph_creature(name) do
    card(name,
      types: [:creature],
      mana_cost: %{generic: 4, R: 1},
      colors: [:red],
      power: 4,
      toughness: 5,
      abilities: [
        %{id: {:line, 1}, line: 1, kind: :morph, cost: [{:mana, %{R: 1}}]}
      ]
    )
  end

  defp foretell_spell(name) do
    card(name,
      types: [:instant],
      mana_cost: %{generic: 1, U: 2},
      colors: [:blue],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          effect: {:change_life, :gain, :controller, 2}
        },
        %{id: {:line, 2}, line: 2, kind: :foretell, cost: [{:mana, %{generic: 1, U: 1}}]}
      ]
    )
  end

  defp hand_mana_card do
    card("Hand Filter Mana",
      types: [:creature],
      mana_cost: %{generic: 2, G: 1},
      colors: [:green],
      power: 1,
      toughness: 1,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:hand],
          cost: [{:mana, %{generic: 1}}],
          targets: [],
          max_per_turn: 1,
          effect: {:add_mana_choice, [:G, :U], 2},
          text: "{1}: Add two mana of any one color. Activate only once each turn."
        }
      ]
    )
  end

  test "for_broadcast merges controller-permitted face_up on stack and battlefield, foretold exile, and stays symmetric across mirrored seats while keeping unrevealed exile redacted" do
    morph_a = morph_creature("Morph Stack Angel")
    morph_b = morph_creature("Morph Board Titan")
    ft_card = foretell_spell("Foretold Vision")
    hidden_exile = card("Truly Secret Exile", types: [:sorcery], mana_cost: %{U: 1})

    {:ok, st0, labels} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat2",
        step: :precombat_main,
        players: %{
          "seat1" => %{
            hand: [%{card_def: card("Seat1 Secret", types: [:instant], mana_cost: %{U: 1})}]
          },
          "seat2" => %{
            hand: [
              %{label: :morph_stack, card_def: morph_a},
              %{label: :morph_bf, card_def: morph_b},
              %{label: :foretell, card_def: ft_card}
            ],
            battlefield: List.duplicate(%{card_def: mountain()}, 8),
            exile: [%{label: :secret_exile, card_def: hidden_exile}]
          }
        },
        seed: 10
      })

    # Make :secret_exile unrevealed face-down exiled (hidden from BOTH players, CR 406.3)
    secret_exile_oid = Projection.omniscient(st0).entity_to_object[labels.secret_exile]
    st0 = put_in(st0.objects[secret_exile_oid].face_down?, true)

    # Seat2 foretells :foretell into exile (owner-permitted identity in exile)
    ft_oid = Projection.omniscient(st0).entity_to_object[labels.foretell]

    {:awaiting_input, "seat2", %{kind: :pay_mana}, st_ft_pay, _} =
      Engine.handle_action(st0, "seat2", {:special_action, ft_oid, :foretell, %{}})

    {:ok, st1, _} = Preme.PaymentPlanner.auto_pay(st_ft_pay, "seat2", sources: :auto)

    # Seat2 casts morph_bf face-down and resolves it onto battlefield
    mbf_oid = Projection.omniscient(st1).entity_to_object[labels.morph_bf]

    {:awaiting_input, "seat2", %{kind: :pay_mana}, st_mbf_pay, _} =
      Engine.handle_action(st1, "seat2", {:cast_spell, mbf_oid, %{using: :morph}})

    {:ok, st2, _} = Preme.PaymentPlanner.auto_pay(st_mbf_pay, "seat2", sources: :auto)
    {:ok, st3, _} = Engine.handle_action(st2, "seat2", :pass_priority)
    {:ok, st4, _} = Engine.handle_action(st3, "seat1", :pass_priority)

    # Seat2 casts morph_stack face-down and leaves it on the stack!
    mst_oid = Projection.omniscient(st4).entity_to_object[labels.morph_stack]

    {:awaiting_input, "seat2", %{kind: :pay_mana}, st_mst_pay, _} =
      Engine.handle_action(st4, "seat2", {:cast_spell, mst_oid, %{using: :morph}})

    {:ok, st5, _} = Preme.PaymentPlanner.auto_pay(st_mst_pay, "seat2", sources: :auto)

    # Verify per-player projections first: seat1 cannot see seat2's morphs or foretold card
    p1 = Projection.for_player(st5, "seat1")
    p2 = Projection.for_player(st5, "seat2")
    assert Enum.find(p1.stack, & &1.face_down?)[:face_up] == nil
    assert Enum.find(p2.stack, & &1.face_down?)[:face_up].name == "Morph Stack Angel"
    assert Enum.find(p1.battlefield, & &1.face_down?)[:face_up] == nil
    assert Enum.find(p2.battlefield, & &1.face_down?)[:face_up].name == "Morph Board Titan"

    # Broadcast from BOTH seat orderings preserves stack face_up, battlefield face_up,
    # foretold identity, and keeps unrevealed exile redacted!
    bc12 = BroadcastProjection.for_broadcast(st5, "seat1", "seat2")
    bc21 = BroadcastProjection.for_broadcast(st5, "seat2", "seat1")

    for bc <- [bc12, bc21] do
      assert bc.broadcast? == true
      assert Enum.find(bc.stack, & &1.face_down?).face_up.name == "Morph Stack Angel"
      assert Enum.find(bc.stack, & &1.face_down?).revealed_to_broadcast? == true
      assert Enum.find(bc.battlefield, & &1.face_down?).face_up.name == "Morph Board Titan"
      assert Enum.find(bc.battlefield, & &1.face_down?).revealed_to_broadcast? == true

      # Foretold card visible to broadcast; truly hidden face-down exile stays nil!
      assert Enum.any?(
               bc.exile,
               &(&1.name == "Foretold Vision" and &1[:revealed_to_broadcast?] == true)
             )

      secret = Enum.find(bc.exile, &(&1.object_id == secret_exile_oid))
      assert secret.name == nil
      assert Map.get(secret, :face_up) == nil
      assert Map.get(secret, :revealed_to_broadcast?) == nil

      # Both seats' hands are open lists
      assert is_list(bc.players["seat1"].hand)
      assert is_list(bc.players["seat2"].hand)
    end

    # Mirror symmetry across zones and players
    assert bc12.players == bc21.players
    assert bc12.battlefield == bc21.battlefield
    assert bc12.stack == bc21.stack
    assert bc12.exile == bc21.exile

    # Codec gzip round-trip preserves broadcast projection losslessly
    encoded = Codec.encode_gzip!(bc12)
    assert {:ok, decoded} = Codec.decode_gzip(encoded)
    assert decoded == bc12
  end

  test "merge_filtered_events preserves repeated same-type events with distinct visibility and stays symmetric" do
    s1_only = %{
      type: :cards_shown,
      actor_player_id: "seat1",
      player_id: "seat1",
      viewers: ["seat1"],
      cards: [%{object_id: 25, name: "Counterspell"}]
    }

    shared_s1 = %{
      type: :cards_shown,
      actor_player_id: "seat2",
      player_id: "seat2",
      viewers: ["seat1", "seat2"],
      cards: [%{object_id: nil, name: "Island"}]
    }

    shared_s2 = %{
      type: :cards_shown,
      actor_player_id: "seat2",
      player_id: "seat2",
      viewers: ["seat1", "seat2"],
      cards: [%{object_id: 30, name: "Island"}]
    }

    merged_12 = BroadcastProjection.merge_filtered_events([s1_only, shared_s1], [shared_s2])
    merged_21 = BroadcastProjection.merge_filtered_events([shared_s2], [s1_only, shared_s1])

    assert length(merged_12) == 2
    assert Enum.at(merged_12, 0) == s1_only
    assert Enum.at(merged_12, 1) == shared_s2
    assert merged_21 == merged_12

    # Codec round-trip preserves merged events losslessly
    assert {:ok, ^merged_12} = merged_12 |> Codec.encode_gzip!() |> Codec.decode_gzip()

    # Transition-level BroadcastProjection.filter_events with real CardsShown structs
    c1 = card("Counterspell", types: [:instant], mana_cost: %{U: 2})
    c2 = card("Island", supertypes: [:basic], types: [:land], subtypes: ["Island"])

    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        players: %{
          "seat1" => %{hand: [%{label: :c1, card_def: c1}]},
          "seat2" => %{hand: [%{label: :c2, card_def: c2}]}
        },
        seed: 12
      })

    eid1 = labels.c1
    eid2 = labels.c2
    oid2 = Projection.omniscient(st).entity_to_object[eid2]

    raw = [
      %Events.CardsShown{
        entity_ids: [eid1],
        viewers: ["seat1"],
        reason: :look
      },
      %Events.CardsShown{
        entity_ids: [eid2],
        viewers: ["seat1", "seat2"],
        reason: :reveal
      }
    ]

    ev12 = BroadcastProjection.filter_events(raw, st, st, "seat1", "seat2")
    ev21 = BroadcastProjection.filter_events(raw, st, st, "seat2", "seat1")
    assert length(ev12) == 2
    assert Enum.any?(ev12, &Enum.any?(&1.cards, fn c -> c.name == "Counterspell" end))

    assert Enum.any?(
             ev12,
             &Enum.any?(&1.cards, fn c -> c.name == "Island" and c.object_id == oid2 end)
           )

    assert ev21 == ev12
  end

  test "E28 private hand mana activation IDs stay hidden from opponent yet merge symmetrically in broadcast" do
    {:ok, st, labels} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{
          "seat1" => %{
            hand: [%{label: :guide, card_def: hand_mana_card()}],
            battlefield: [%{card_def: mountain()}]
          },
          "seat2" => %{}
        },
        seed: 14
      })

    oid = Projection.omniscient(st).entity_to_object[labels.guide]

    {:awaiting_input, "seat1", %{kind: :pay_mana} = pay_pr, st_pay, _} =
      Engine.handle_action(st, "seat1", {:activate_ability, oid, {:line, 1}})

    {:awaiting_input, "seat1", %{kind: :choose_mana} = cm_pr, st_cm, _} =
      Engine.handle_action(st_pay, "seat1", {:respond, pay_pr.id, :auto_pay})

    {:ok, after_st, raw_events} =
      Engine.handle_action(st_cm, "seat1", {:respond, cm_pr.id, :G})

    p1_evs = Projection.filter_events(raw_events, st_cm, after_st, "seat1")
    p2_evs = Projection.filter_events(raw_events, st_cm, after_st, "seat2")
    bc12_evs = BroadcastProjection.filter_events(raw_events, st_cm, after_st, "seat1", "seat2")
    bc21_evs = BroadcastProjection.filter_events(raw_events, st_cm, after_st, "seat2", "seat1")

    p1_act = Enum.find(p1_evs, &(&1.type == :activate_ability))
    p2_act = Enum.find(p2_evs, &(&1.type == :activate_ability))
    bc12_act = Enum.find(bc12_evs, &(&1.type == :activate_ability))
    bc21_act = Enum.find(bc21_evs, &(&1.type == :activate_ability))

    assert p1_act.mana_ability? == true
    assert p1_act.source == %{object_id: oid, name: "Hand Filter Mana"}
    assert p2_act.source == %{object_id: nil, name: "Hand Filter Mana"}
    assert bc12_act.source == %{object_id: oid, name: "Hand Filter Mana"}
    assert bc21_act == bc12_act

    # Opponent's formatted ModelContext never contains the private hand object_id
    p2_view = ModelContext.format_view(Projection.for_player(after_st, "seat2"), %{}, p2_evs)
    refute p2_view =~ "##{oid}"
  end

  test "broadcast-only data is rejected by DecisionClient and SmartPass, stripped by ModelContext, and never fed by Recorder" do
    {:ok, st, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        step: :precombat_main,
        players: %{
          "seat1" => %{
            battlefield: [%{card_def: mountain()}],
            hand: [%{card_def: card("Seat1 Spell", types: [:sorcery], mana_cost: %{R: 1})}]
          },
          "seat2" => %{
            hand: [
              %{card_def: card("TopSecret Opponent Bomb", types: [:sorcery], mana_cost: %{U: 2})}
            ],
            battlefield: [%{card_def: morph_creature("TopSecret Morph")}]
          }
        },
        seed: 15
      })

    # Make seat2's morph creature face down on battlefield
    [m_oid] =
      st.objects
      |> Enum.filter(fn {_id, obj} ->
        obj.controller_id == "seat2" and obj.zone == :battlefield
      end)
      |> Enum.map(&elem(&1, 0))

    st = put_in(st.objects[m_oid].face_down?, true)

    bc = BroadcastProjection.for_broadcast(st, "seat1", "seat2")
    legal = Engine.legal_actions(st, "seat1")
    ctx = DecisionClient.new_ctx(backend: :heuristic)

    assert_raise ArgumentError, ~r/broadcast projection/, fn ->
      DecisionClient.choose_action(bc, legal, [], ctx)
    end

    assert_raise ArgumentError, ~r/broadcast projection/, fn ->
      DecisionClient.answer_prompt(bc, %{id: 1, kind: :confirm_may, options: %{}}, [], ctx)
    end

    assert_raise ArgumentError, ~r/broadcast projection/, fn ->
      SmartPass.auto_pass?(bc, "seat1", legal, true)
    end

    # ModelContext.format_view sanitizes broadcast projections so opponent private data cannot leak
    text = ModelContext.format_view(bc, %{}, [])
    refute text =~ "TopSecret Opponent Bomb"
    refute text =~ "TopSecret Morph"

    # Recorder passes only player-scoped projections (never broadcast?: true) to scorers
    {a, b, setup} = Demo.setup()
    parent = self()

    scorer = fn req ->
      send(parent, {:proj_broadcast_flag, Map.get(req.proj, :broadcast?)})

      answers =
        Map.new(req.questions, fn {qk, q} ->
          case q["type"] do
            "choice" ->
              keys = q["criteria"] |> Map.keys() |> Enum.sort()

              {qk,
               %{"probabilities" => Map.new(keys, &{&1, if(&1 == hd(keys), do: 1.0, else: 0.0)})}}

            "noul" ->
              {qk, %{"noul" => 1.0}}

            "score" ->
              {qk, %{"score" => 3.0}}
          end
        end)

      {:ok, answers}
    end

    {:ok, _replay} =
      PremeAgents.record(
        a,
        b,
        [
          seed: 43,
          max_turns: 2,
          seat1_backend: :local,
          seat1_client_opts: [local_scorer: scorer]
        ] ++ setup
      )

    flags = drain_flags([])
    assert flags != []
    assert Enum.all?(flags, &is_nil/1)
  end

  test "hidden-card swap invariance: swapping hidden opponent hand, library, and face-down morph leaves acting player view, prompts, and actions identical" do
    bolt =
      card("Quick Spark",
        types: [:instant],
        mana_cost: %{R: 1},
        colors: [:red],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    setup_variant = fn hand_name, lib_name, morph_name ->
      {:ok, st, _} =
        Engine.from_setup(%{
          turn_order: ["seat1", "seat2"],
          active_player_id: "seat1",
          step: :precombat_main,
          players: %{
            "seat1" => %{
              battlefield: [%{card_def: mountain()}],
              hand: [%{card_def: bolt}]
            },
            "seat2" => %{
              hand: [%{card_def: card(hand_name, types: [:sorcery], mana_cost: %{U: 2})}],
              library: [
                %{card_def: card("Library Top", types: [:land])},
                %{card_def: card(lib_name, types: [:creature], power: 5, toughness: 5)}
              ],
              battlefield: [%{card_def: morph_creature(morph_name)}]
            }
          },
          seed: 21
        })

      [m_oid] =
        st.objects
        |> Enum.filter(fn {_id, obj} ->
          obj.controller_id == "seat2" and obj.zone == :battlefield
        end)
        |> Enum.map(&elem(&1, 0))

      put_in(st.objects[m_oid].face_down?, true)
    end

    st_a = setup_variant.("Hidden Hand Alpha", "Hidden Deep Alpha", "Hidden Morph Alpha")
    st_b = setup_variant.("Hidden Hand Beta", "Hidden Deep Beta", "Hidden Morph Beta")

    # Broadcast projection DOES observe the hidden opponent hand and morph swap
    refute BroadcastProjection.for_broadcast(st_a, "seat1", "seat2") ==
             BroadcastProjection.for_broadcast(st_b, "seat1", "seat2")

    # Acting player's projection is byte-identical
    proj_a = Projection.for_player(st_a, "seat1")
    proj_b = Projection.for_player(st_b, "seat1")
    assert proj_a == proj_b

    # DecisionClient prompts and chosen action are byte-identical
    scorer = fn req ->
      keys = req.questions["action"]["criteria"] |> Map.keys() |> Enum.sort()

      {:ok,
       %{
         "action" => %{
           "probabilities" => Map.new(keys, &{&1, if(&1 == hd(keys), do: 1.0, else: 0.0)})
         }
       }}
    end

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: scorer)

    {act_a, trace_a, _} =
      DecisionClient.choose_action(proj_a, Engine.legal_actions(st_a, "seat1"), [], ctx)

    {act_b, trace_b, _} =
      DecisionClient.choose_action(proj_b, Engine.legal_actions(st_b, "seat1"), [], ctx)

    assert act_a == act_b
    assert trace_a.prompt_requests == trace_b.prompt_requests
    assert ModelContext.format_view(proj_a, ctx, []) == ModelContext.format_view(proj_b, ctx, [])
  end

  defp drain_flags(acc) do
    receive do
      {:proj_broadcast_flag, flag} -> drain_flags([flag | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
