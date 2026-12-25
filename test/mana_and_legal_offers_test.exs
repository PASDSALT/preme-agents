defmodule PremeAgents.ManaAndLegalOffersTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, Engine, ManaCost, ManaPool, Projection}
  alias PremeAgents.{ActionDedup, DecisionClient}

  defp card(name, opts) do
    mana_cost = Keyword.get(opts, :mana_cost)

    %CardDefinition{
      oracle_id: "d7-mana-" <> String.downcase(String.replace(name, ~r/[^a-zA-Z0-9]+/, "-")),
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
      faces: Keyword.get(opts, :faces, []),
      supported?: true
    }
  end

  defp basic_land(name, subtype),
    do: card(name, supertypes: [:basic], types: [:land], subtypes: [subtype])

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
          effect: {:add_mana, :W, 2, %{only_for: {:subtype, "Angel"}}},
          text: "{T}: Add {W}{W}. Spend this mana only to cast an Angel spell."
        }
      ]
    )
  end

  defp mana_dork do
    card("Green Dork",
      types: [:creature],
      mana_cost: %{G: 1},
      colors: [:green],
      power: 1,
      toughness: 1,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:add_mana, :G, 1},
          text: "{T}: Add {G}."
        }
      ]
    )
  end

  defp fuse_split_card do
    half1 =
      card("Growth Half",
        types: [:sorcery],
        mana_cost: %{generic: 3, G: 1},
        colors: [:green],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 3}},
          %{id: {:line, 2}, line: 2, kind: :keyword, keywords: [:fuse]}
        ]
      )

    half2 =
      card("Light Half",
        types: [:sorcery],
        mana_cost: %{W: 1},
        colors: [:white],
        abilities: [
          %{id: {:line, 3}, line: 3, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    card("Growth Half // Light Half",
      layout: "split",
      types: [:sorcery],
      mana_cost: %{generic: 3, G: 1},
      colors: [:green, :white],
      abilities: half1.abilities ++ half2.abilities,
      faces: [half1, half2]
    )
  end

  defp adventure_card do
    front =
      card("Giant Explorer",
        types: [:creature],
        mana_cost: %{generic: 2, R: 1},
        colors: [:red],
        power: 4,
        toughness: 3
      )

    back =
      card("Quick Spark",
        types: [:instant],
        subtypes: ["Adventure"],
        mana_cost: %{R: 1},
        colors: [:red],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    card("Giant Explorer // Quick Spark",
      layout: "adventure",
      types: [:creature],
      mana_cost: %{generic: 2, R: 1},
      colors: [:red],
      power: 4,
      toughness: 3,
      faces: [front, back]
    )
  end

  defp mdfc_card do
    front =
      card("Verdant Study",
        types: [:sorcery],
        mana_cost: %{generic: 2, G: 1},
        colors: [:green],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    back =
      card("Verdant Glade",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            mana_ability?: true,
            source_zones: [:battlefield],
            cost: [:tap],
            effect: {:add_mana, :G, 1},
            text: "{T}: Add {G}."
          }
        ]
      )

    card("Verdant Study // Verdant Glade",
      layout: "modal_dfc",
      types: [:sorcery],
      mana_cost: %{generic: 2, G: 1},
      colors: [:green],
      abilities: front.abilities,
      faces: [front, back]
    )
  end

  test "floating mana pool is counted once and summoning-sick mana dorks are excluded" do
    {:ok, base_st, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        players: %{"seat1" => %{}, "seat2" => %{}},
        seed: 1
      })

    for n <- [0, 1, 3] do
      st =
        if n == 0,
          do: base_st,
          else: update_in(base_st.players["seat1"].mana_pool, &ManaPool.add(&1, :R, n))

      proj = Projection.for_player(st, "seat1")
      summary = Projection.mana_summary(proj, "seat1")

      assert summary.floating_total == n
      assert summary.untapped_sources == 0
      assert summary.floating_plus_untapped_sources == n
      assert summary.estimate_only? == true
      assert ActionDedup.estimated_available_mana(proj, "seat1") == n
      assert ActionDedup.total_available_mana(proj, "seat1") == n
    end

    # Summoning-sick creature mana source does not inflate estimated_available_mana
    {:ok, sick_st, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        players: %{
          "seat1" => %{battlefield: [%{card_def: mana_dork()}]},
          "seat2" => %{}
        },
        seed: 2
      })

    [dork_oid] =
      sick_st.objects
      |> Enum.filter(fn {_id, obj} -> obj.zone == :battlefield end)
      |> Enum.map(&elem(&1, 0))

    sick_st = put_in(sick_st.objects[dork_oid].controlled_since_turn_start, nil)
    sick_proj = Projection.for_player(sick_st, "seat1")
    assert Projection.mana_summary(sick_proj, "seat1").untapped_sources == 0
    assert ActionDedup.estimated_available_mana(sick_proj, "seat1") == 0
  end

  test "payable unsure casts survive for multi-mana, external discounts, alternate faces, Phyrexian mana, and restricted sources" do
    mountain = basic_land("Mountain", "Mountain")
    plains = basic_land("Plains", "Plains")

    hill_giant =
      card("Hill Giant",
        types: [:creature],
        mana_cost: %{generic: 3, R: 1},
        power: 3,
        toughness: 3
      )

    three_blast =
      card("Three Blast",
        types: [:sorcery],
        mana_cost: %{generic: 2, R: 1},
        colors: [:red],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 2}}
        ]
      )

    {:ok, hybrid2_cost} = ManaCost.parse("{2/B}{2/B}")

    hybrid2_spell =
      card("Two-Or-Black Boon",
        types: [:sorcery],
        mana_cost: hybrid2_cost,
        colors: [:black],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ]
      )

    swamp = basic_land("Swamp", "Swamp")

    angel =
      card("Serra Test Angel",
        types: [:creature],
        subtypes: ["Angel"],
        mana_cost: %{W: 2},
        colors: [:white],
        power: 4,
        toughness: 4
      )

    cases = [
      {
        "multi-mana source",
        %{
          battlefield: [
            %{card_def: double_rock()},
            %{card_def: mountain},
            %{card_def: optional_well()}
          ],
          hand: [%{card_def: hill_giant}]
        },
        fn act -> match?({:cast_spell, _, _}, act) end
      },
      {
        "external sorcery discount",
        %{
          battlefield: [
            %{card_def: sorcery_discounter(2)},
            %{card_def: mountain},
            %{card_def: optional_well()}
          ],
          hand: [%{card_def: three_blast}]
        },
        fn act -> match?({:cast_spell, _, _}, act) end
      },
      {
        "alternate split face 2",
        %{
          battlefield: [%{card_def: plains}, %{card_def: optional_well()}],
          hand: [%{card_def: fuse_split_card()}]
        },
        fn act -> match?({:cast_spell, _, %{face: 2}}, act) end
      },
      {
        "alternate adventure face 2",
        %{
          battlefield: [%{card_def: mountain}, %{card_def: optional_well()}],
          hand: [%{card_def: adventure_card()}]
        },
        fn act -> match?({:cast_spell, _, %{face: 2}}, act) end
      },
      {
        "two-generic hybrid {2/B}{2/B} paid with two Swamps",
        %{
          battlefield: [%{card_def: swamp}, %{card_def: swamp}, %{card_def: optional_well()}],
          hand: [%{card_def: hybrid2_spell}]
        },
        fn act -> match?({:cast_spell, _, _}, act) end
      },
      {
        "restricted Angel mana source",
        %{
          battlefield: [%{card_def: angel_fountain()}, %{card_def: optional_well()}],
          hand: [%{card_def: angel}]
        },
        fn act -> match?({:cast_spell, _, _}, act) end
      }
    ]

    for {label, seat1_setup, matcher} <- cases do
      {:ok, st, _} =
        Engine.from_setup(%{
          turn_order: ["seat1", "seat2"],
          players: %{"seat1" => seat1_setup, "seat2" => %{}},
          seed: 7
        })

      proj = Projection.for_player(st, "seat1")
      {legal, stats} = Engine.legal_actions_with_stats(st, "seat1")
      cast = Enum.find(legal, matcher)
      assert cast != nil, "expected legal cast for #{label}; legal=#{inspect(legal)}"

      kept =
        legal
        |> ActionDedup.prune_unpayable_unsure(stats.unsure_actions, proj, "seat1")
        |> ActionDedup.prune_redundant_actions(proj)

      assert cast in kept,
             "payable cast dropped for #{label}; unsure=#{inspect(stats.unsure_actions)}"

      deduped = ActionDedup.dedup_legal_actions(kept, proj, fn a, _ -> inspect(a) end)

      assert Enum.any?(deduped, fn {act, _, _} -> act == cast end),
             "cast missing after dedup for #{label}"
    end

    # Also verify synthetic Phyrexian mana cost projection (payable with life at 0 mana)
    # is never dropped by prune_unpayable_unsure.
    phyrex_proj = %{
      viewer_id: "seat1",
      turn_order: ["seat1", "seat2"],
      battlefield: [],
      stack: [],
      exile: [],
      command: [],
      players: %{
        "seat1" => %{
          id: "seat1",
          life: 20,
          mana_pool: %{},
          graveyard: [],
          hand: [
            %{
              object_id: 777,
              name: "Phyrexian Probe",
              controller_id: "seat1",
              owner_id: "seat1",
              zone: :hand,
              types: [:sorcery],
              subtypes: [],
              supertypes: [],
              mana_cost: %{{:phyrexian, :U} => 1},
              keywords: [],
              abilities: []
            }
          ]
        },
        "seat2" => %{id: "seat2", life: 20, mana_pool: %{}, graveyard: [], hand: %{count: 0}}
      }
    }

    phyrex_cast = {:cast_spell, 777, %{using: :normal}}

    assert ActionDedup.prune_unpayable_unsure(
             [:pass_priority, phyrex_cast],
             [phyrex_cast],
             phyrex_proj,
             "seat1"
           ) == [:pass_priority, phyrex_cast]
  end

  test "distinct faces, casting methods, permission sources, and :turn_face_up options stay distinct with clear labels" do
    forest = basic_land("Forest", "Forest")
    plains = basic_land("Plains", "Plains")
    mountain = basic_land("Mountain", "Mountain")

    {:ok, st, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        players: %{
          "seat1" => %{
            battlefield:
              List.duplicate(%{card_def: forest}, 4) ++
                List.duplicate(%{card_def: plains}, 2) ++
                List.duplicate(%{card_def: mountain}, 3),
            hand: [
              %{card_def: fuse_split_card()},
              %{card_def: adventure_card()},
              %{card_def: mdfc_card()}
            ]
          },
          "seat2" => %{}
        },
        seed: 9
      })

    proj = Projection.for_player(st, "seat1")
    legal = Engine.legal_actions(st, "seat1")

    split_casts =
      Enum.filter(legal, fn
        {:cast_spell, oid, _} ->
          Enum.any?(
            proj.players["seat1"].hand,
            &(&1.object_id == oid and &1.name == "Growth Half // Light Half")
          )

        _ ->
          false
      end)

    assert length(split_casts) == 3

    adv_casts =
      Enum.filter(legal, fn
        {:cast_spell, oid, _} ->
          Enum.any?(
            proj.players["seat1"].hand,
            &(&1.object_id == oid and &1.name =~ "Giant Explorer")
          )

        _ ->
          false
      end)

    assert length(adv_casts) == 2

    mdfc_actions =
      Enum.filter(legal, fn
        {k, oid, _} when k in [:cast_spell, :play_land] ->
          Enum.any?(
            proj.players["seat1"].hand,
            &(&1.object_id == oid and &1.name =~ "Verdant Study")
          )

        _ ->
          false
      end)

    assert length(mdfc_actions) == 2

    # Run through DecisionClient.choose_action and verify every option survives with distinct descriptions
    parent = self()

    scorer = fn req ->
      send(parent, {:criteria, req.questions["action"]["criteria"], req.items})
      keys = Map.keys(req.questions["action"]["criteria"]) |> Enum.sort()

      {:ok,
       %{
         "action" => %{
           "probabilities" => Map.new(keys, &{&1, if(&1 == hd(keys), do: 1.0, else: 0.0)})
         }
       }}
    end

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: scorer, tactical_hints?: false)
    {_act, _trace, _ctx2} = DecisionClient.choose_action(proj, legal, [], ctx)

    assert_receive {:criteria, criteria, items}
    item_actions = Enum.map(items, &elem(&1, 1))
    api_descs = Map.values(criteria)
    pretty_descs = Enum.map(items, &elem(&1, 3))

    for act <- split_casts ++ adv_casts ++ mdfc_actions do
      assert act in item_actions,
             "expected #{inspect(act)} to remain distinct in DecisionClient offer"
    end

    assert length(Enum.uniq(api_descs)) == length(api_descs)
    assert length(Enum.uniq(pretty_descs)) == length(pretty_descs)

    # Also verify synthetic distinct casting methods, :with permission sources, and :turn_face_up methods
    spell_oid = hd(proj.players["seat1"].hand).object_id
    perm_a = hd(proj.battlefield).object_id
    perm_b = Enum.at(proj.battlefield, 4).object_id

    morph_obj = %{
      object_id: 9999,
      name: nil,
      controller_id: "seat1",
      owner_id: "seat1",
      zone: :battlefield,
      types: [:creature],
      subtypes: [],
      supertypes: [],
      colors: [],
      power: 2,
      toughness: 2,
      counters: %{},
      damage_marked: 0,
      keywords: [],
      abilities: [],
      attached_to: nil,
      tapped?: false,
      summoning_sick?: false,
      face_down?: true,
      face_up: %{name: "Hidden Angel", mana_cost: %{generic: 4, W: 2}, power: 4, toughness: 5}
    }

    proj_extra = Map.update!(proj, :battlefield, &[morph_obj | &1])

    synthetic_actions = [
      :pass_priority,
      {:cast_spell, spell_oid, %{using: :normal, face: 1}},
      {:cast_spell, spell_oid, %{using: :foretell}},
      {:cast_spell, spell_oid, %{using: :plot}},
      {:cast_spell, spell_oid, %{using: :normal, with: perm_a}},
      {:cast_spell, spell_oid, %{using: :normal, with: perm_b}},
      {:special_action, 9999, :turn_face_up, %{using: :morph}},
      {:special_action, 9999, :turn_face_up, %{using: :mana_cost}}
    ]

    {_a2, _t2, _c3} = DecisionClient.choose_action(proj_extra, synthetic_actions, [], ctx)
    assert_receive {:criteria, syn_criteria, syn_items}

    assert length(syn_items) == length(synthetic_actions)
    assert length(Enum.uniq(Map.values(syn_criteria))) == length(synthetic_actions)
    assert length(Enum.uniq(Enum.map(syn_items, &elem(&1, 3)))) == length(synthetic_actions)

    assert Enum.any?(
             Map.values(syn_criteria),
             &(&1 =~ "turn_face_up via morph" and &1 =~ "Hidden Angel")
           )

    assert Enum.any?(
             Map.values(syn_criteria),
             &(&1 =~ "turn_face_up via mana_cost" and &1 =~ "Hidden Angel")
           )
  end
end
