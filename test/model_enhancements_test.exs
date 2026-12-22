defmodule PremeAgents.ModelEnhancementsTest do
  use ExUnit.Case, async: true

  defp one_hot(criteria, choice),
    do: Map.new(criteria, fn {k, _} -> {k, if(k == choice, do: 1.0, else: 0.0)} end)

  alias PremeAgents.ActionDedup
  alias PremeAgents.CoordinatedDecision
  alias PremeAgents.DecisionClient
  alias PremeAgents.ModelContext
  alias PremeAgents.SmartPass

  defp card(oid, name, opts) do
    %{
      object_id: oid,
      name: name,
      controller_id: Keyword.get(opts, :controller_id, "seat1"),
      owner_id: Keyword.get(opts, :owner_id, Keyword.get(opts, :controller_id, "seat1")),
      zone: Keyword.get(opts, :zone, :hand),
      kind: Keyword.get(opts, :kind, :card),
      types: Keyword.get(opts, :types, [:instant]),
      subtypes: Keyword.get(opts, :subtypes, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: Keyword.get(opts, :mana_cost),
      power: Keyword.get(opts, :power),
      toughness: Keyword.get(opts, :toughness),
      loyalty: nil,
      defense: nil,
      counters: Keyword.get(opts, :counters, %{}),
      damage_marked: Keyword.get(opts, :damage_marked, 0),
      keywords: Keyword.get(opts, :keywords, []),
      abilities: Keyword.get(opts, :abilities, []),
      attached_to: Keyword.get(opts, :attached_to),
      summoning_sick?: Keyword.get(opts, :summoning_sick?, false),
      tapped?: Keyword.get(opts, :tapped?, false),
      face_down?: Keyword.get(opts, :face_down?, false)
    }
  end

  defp base_proj(overrides \\ %{}) do
    Map.merge(
      %{
        viewer_id: "seat1",
        status: :in_progress,
        turn_number: 6,
        turn_order: ["seat1", "seat2"],
        active_player_id: "seat1",
        priority_player_id: "seat1",
        phase: :precombat_main,
        step: :precombat_main,
        combat: nil,
        battlefield: [
          card(1, "Island",
            zone: :battlefield,
            types: [:land],
            subtypes: ["Island"],
            supertypes: [:basic]
          ),
          card(2, "Adarkar Wastes",
            zone: :battlefield,
            types: [:land],
            abilities: [%{id: :m1, kind: :mana, text: "{T}: Add {W} / {U}."}]
          )
        ],
        stack: [],
        exile: [
          card(90, "Swords to Plowshares", zone: :exile, owner_id: "seat1"),
          card(91, nil, zone: :exile, owner_id: "seat2", face_down?: true)
        ],
        command: [],
        players: %{
          "seat1" => %{
            id: "seat1",
            name: "Jev",
            life: 20,
            counters: %{},
            mana_pool: %{},
            emblems: [],
            hand: [
              card(10, "Annul", mana_cost: %{U: 1}),
              card(11, "Annul", mana_cost: %{U: 1})
            ],
            library: %{count: 50, top: nil},
            graveyard: [card(80, "Wrath of God", zone: :graveyard, types: [:sorcery])]
          },
          "seat2" => %{
            id: "seat2",
            name: "Gemini Decision",
            life: 18,
            counters: %{},
            mana_pool: %{},
            emblems: [],
            hand: %{count: 5},
            library: %{count: 48, top: nil},
            graveyard: [card(81, "Myr Enforcer", zone: :graveyard, owner_id: "seat2")]
          }
        },
        pending_prompt: nil
      },
      overrides
    )
  end

  test "ModelContext formats open Top 8 decklists, untapped mana colors, exile, notepad, and recent plays" do
    proj = base_proj()

    ctx = %{
      deck_name: "2004 UW Control",
      deck_strategy: "Counter artifacts and wipe boards.",
      deck_cards: [
        %{card: "Annul", count: 4},
        %{card: "Wrath of God", count: 4},
        %{card: "Island", count: 12}
      ],
      opponent_deck_name: "2004 Mirrodin Affinity",
      opponent_deck_strategy: "Artifact aggro + Shrapnel Blast.",
      opponent_deck_cards: [
        %{card: "Myr Enforcer", count: 4},
        %{card: "Shrapnel Blast", count: 4}
      ],
      known_opp_hand: ["Paladin en-Vec"]
    }

    events = [
      %{type: :turn_started, turn_number: 5},
      %{type: :phase_changed, phase: :main},
      %{type: :play_land, player_id: "seat2", card: %{name: "Great Furnace"}},
      %{type: :cast_spell, player_id: "seat2", card: %{name: "Myr Enforcer"}},
      %{type: :turn_started, turn_number: 6},
      %{type: :cast_spell, player_id: "seat1", card: %{name: "Wrath of God"}}
    ]

    text = ModelContext.format_view(proj, ctx, events)

    assert text =~ "TOURNAMENT MATCHUP (Open Top 8 Decklists):"
    assert text =~ "2x Annul, 3x Wrath of God, 11x Island"
    assert text =~ "3x Myr Enforcer, 4x Shrapnel Blast"
    assert text =~ "Untapped mana: 2 (1U + [W/U])"
    assert text =~ "EXILE:\n  seat1: Swords to Plowshares\n  seat2: 1 face-down"
    assert text =~ "KNOWN OPPONENT CARDS IN HAND (legally revealed/bounced): Paladin en-Vec"
    assert text =~ "RECENT PLAYS:"
    assert text =~ "T5: seat2 played Great Furnace; seat2 cast Myr Enforcer"
    assert text =~ "T6: seat1 cast Wrath of God"
  end

  test "ModelContext.update_known_opp_hand legally tracks bounced opponent cards until cast" do
    known =
      ModelContext.update_known_opp_hand(
        [],
        [
          %{
            type: :move_zone,
            from: :battlefield,
            to: {:hand, "seat2"},
            card: %{name: "Paladin en-Vec"}
          },
          %{
            type: :move_zone,
            from: {:library, "seat2"},
            to: {:hand, "seat2"},
            card: %{name: "Secret Card"}
          }
        ],
        "seat1"
      )

    assert known == ["Paladin en-Vec"]

    after_cast =
      ModelContext.update_known_opp_hand(
        known,
        [%{type: :cast_spell, player_id: "seat2", card: %{name: "Paladin en-Vec"}}],
        "seat1"
      )

    assert after_cast == []
  end

  test "ActionDedup merges duplicate spells in hand and identical untapped permanents, preserving enchanted copies" do
    col1 =
      card(21, "Celestial Colonnade",
        zone: :battlefield,
        types: [:land],
        abilities: [%{id: :anim, text: "{3}{W}{U}: Become 4/4."}]
      )

    col2 =
      card(22, "Celestial Colonnade",
        zone: :battlefield,
        types: [:land],
        abilities: [%{id: :anim, text: "{3}{W}{U}: Become 4/4."}]
      )

    wolf1 = card(30, "Watchwolf", zone: :battlefield, types: [:creature], power: 3, toughness: 3)
    wolf2 = card(31, "Watchwolf", zone: :battlefield, types: [:creature], power: 3, toughness: 3)

    pillory =
      card(32, "Pillory of the Sleepless",
        zone: :battlefield,
        types: [:enchantment],
        attached_to: 30
      )

    proj = base_proj(%{battlefield: [col1, col2, wolf1, wolf2, pillory]})

    legal = [
      :pass_priority,
      {:cast_spell, 10, %{}},
      {:cast_spell, 11, %{}},
      {:activate_ability, 21, :anim},
      {:activate_ability, 22, :anim}
    ]

    deduped = ActionDedup.dedup_legal_actions(legal, proj, fn act, _ -> inspect(act) end)
    assert length(deduped) == 3

    assert Enum.any?(deduped, fn {_act, api, _} ->
             api =~ "Annul" and api =~ "2 copies in hand"
           end)

    assert Enum.any?(deduped, fn {_act, api, _} ->
             api =~ "Celestial Colonnade" and api =~ "2 identical copies"
           end)

    # Enchanted Watchwolf stays distinct from unenchanted Watchwolf
    deduped_wolves = ActionDedup.dedup_cards([wolf1, wolf2], proj)
    assert length(deduped_wolves) == 2
  end

  test "CoordinatedDecision builds joint attack plans, evasion-filtered block plans, and coordinated Scry 2 plans" do
    wk1 =
      card(101, "White Knight", zone: :battlefield, types: [:creature], power: 2, toughness: 2)

    wk2 =
      card(102, "White Knight", zone: :battlefield, types: [:creature], power: 2, toughness: 2)

    priest =
      card(103, "Soltari Priest",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 1,
        colors: [:white],
        keywords: [:shadow, {:protection, "red"}]
      )

    rider =
      card(201, "Tradewind Rider",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 1,
        toughness: 4,
        colors: [:blue],
        keywords: [:flying]
      )

    proj = base_proj(%{battlefield: [wk1, wk2, priest, rider]})

    # 2 identical White Knights + 1 Soltari Priest = (2+1)*(1+1) = 6 unique attack squads!
    {:joint, atk_plans} =
      CoordinatedDecision.plan_attackers(proj, [101, 102, 103], [{:player, "seat2"}], fn _, _ ->
        "Player seat2"
      end)

    assert length(atk_plans) == 6
    assert Enum.any?(atk_plans, fn {map, _, _} -> map_size(map) == 3 end)

    # Tradewind Rider (flying, no shadow) CANNOT block Soltari Priest (shadow) -> auto empty!
    assert {:auto, %{}} == CoordinatedDecision.plan_blockers(proj, [201], [103])

    # Tradewind Rider CAN block White Knight -> 2 joint plans (No blocks, Block WK)
    {:joint, blk_plans} = CoordinatedDecision.plan_blockers(proj, [201], [101])
    assert length(blk_plans) == 2

    # Scry 2 with two distinct cards produces 5 coordinated ordered outcomes
    c1 = card(301, "Mana Leak", zone: :library)
    c2 = card(302, "Celestial Colonnade", zone: :library)

    {:joint, scry_plans} =
      CoordinatedDecision.plan_scry_or_surveil([c1, c2], proj, {:top, :bottom}, {"Top", "Bottom"})

    assert length(scry_plans) == 5
    assert Enum.any?(scry_plans, fn {res, _, _, _} -> res == %{top: [301, 302], bottom: []} end)
    assert Enum.any?(scry_plans, fn {res, _, _, _} -> res == %{top: [302, 301], bottom: []} end)
    assert Enum.any?(scry_plans, fn {res, _, _, _} -> res == %{top: [301], bottom: [302]} end)
  end

  test "DecisionClient routes previously-heuristic prompts (play_draw, pay_optional_cost, choose_buyback, choose_objects, pay_cost_objects, cleanup_discard, choose_hybrid) to the model API" do
    http_fun = fn _endpoint, _headers, body ->
      decoded = JSON.decode!(body)

      answers =
        Map.new(decoded["questions"], fn
          {qkey, %{"type" => "noul"}} ->
            {qkey, %{"noul" => 0.88}}

          {qkey, %{"type" => "choice", "criteria" => criteria}} ->
            needle =
              case qkey do
                "play_draw" -> "Play first"
                "pay_opt" -> "Pay 2 life"
                "choose_obj" -> "Nevinyrral"
                "sac_obj" -> "Ornithopter"
                "discard" -> "Island"
                "hybrid" -> "{R}{R}{G}{G}"
                _ -> ""
              end

            {picked_key, _} =
              Enum.find(criteria, fn {_k, desc} -> String.contains?(desc, needle) end) ||
                hd(Map.to_list(criteria))

            probs =
              Map.new(criteria, fn {k, _} ->
                {k, if(k == picked_key, do: 0.85, else: 0.05)}
              end)

            {qkey, %{"choice" => picked_key, "probabilities" => probs}}
        end)

      {:ok, {200, [], JSON.encode!(%{"answers" => answers, "usage" => %{"input_tokens" => 250}})}}
    end

    ctx = DecisionClient.new_ctx(backend: :gemini, api_key: "k", http_fun: http_fun)
    proj = base_proj()

    # 1. play_draw uses opts[:players]
    {starter, t1, ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{
          kind: :choose_starting_player,
          message: "Play or draw?",
          options: %{players: ["seat1", "seat2"]}
        },
        [],
        ctx
      )

    assert starter == "seat1"
    assert t1.fallback? == false

    # 2. pay_optional_cost (shockland / Mana Leak)
    {pay?, t2, ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{
          kind: :pay_optional_cost,
          message: "Pay 2 life for Temple Garden?",
          options: %{cost_text: "Pay 2 life"}
        },
        [],
        ctx
      )

    assert pay? == true
    assert t2.fallback? == false

    # 3. choose_buyback (Capsize)
    {buyback?, t3, ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{
          kind: :choose_buyback,
          message: "Pay buyback for Capsize?",
          options: %{buyback_cost_text: "{3}"}
        },
        [],
        ctx
      )

    assert buyback? == true
    assert t3.fallback? == false

    # 4. choose_objects (Impulse with duplicate Islands + Disk)
    disk = card(401, "Nevinyrral's Disk", zone: :library)
    isl1 = card(402, "Island", zone: :library)
    isl2 = card(403, "Island", zone: :library)

    {picked_obj, t4, ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{
          kind: :choose_objects,
          message: "Choose 1 card to put into your hand.",
          options: %{candidates: [isl1, isl2, disk], min: 1, max: 1}
        },
        [],
        ctx
      )

    assert picked_obj == [401]
    assert t4.fallback? == false
    assert length(t4.options) == 2

    # 5. pay_cost_objects (Atog sacrifice)
    thopter = card(501, "Ornithopter", zone: :battlefield)
    enforcer = card(502, "Myr Enforcer", zone: :battlefield)

    {sac_ids, t5, ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{
          kind: :pay_cost_objects,
          message: "Sacrifice an artifact",
          options: %{candidates: [enforcer, thopter], count: 1, cost_kind: :sacrifice}
        },
        [],
        ctx
      )

    assert sac_ids == [501]
    assert t5.fallback? == false

    # 6. cleanup_discard reads opts[:hand]
    h1 = card(601, "Island", zone: :hand, types: [:land])
    h2 = card(602, "Baneslayer Angel", zone: :hand, types: [:creature])

    {disc_ids, t6, ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{kind: :cleanup_discard, message: "Discard 1", options: %{hand: [h1, h2], count: 1}},
        [],
        ctx
      )

    assert disc_ids == [601]
    assert t6.fallback? == false

    # 7. choose_hybrid formats mana cost alternatives cleanly
    {hyb, t7, _ctx} =
      DecisionClient.answer_prompt(
        proj,
        %{
          kind: :choose_hybrid,
          message: "Choose hybrid cost",
          options: %{alternatives: [%{R: 4}, %{R: 2, G: 2}]}
        },
        [],
        ctx
      )

    assert hyb == %{R: 2, G: 2}
    assert t7.fallback? == false

    # 8. SmartPass silently handles bottom-of-library and graveyard ordering
    assert {:ok, [1, 2]} ==
             SmartPass.trivial_prompt_answer(%{
               kind: :order_library_cards,
               options: %{
                 cards: [%{object_id: 1}, %{object_id: 2}],
                 destination: :bottom_any_order
               }
             })

    assert {:ok, [1, 2]} ==
             SmartPass.trivial_prompt_answer(%{
               kind: :order_graveyard_cards,
               options: %{cards: [%{object_id: 1}, %{object_id: 2}]}
             })
  end

  test "ActionDedup.prune_redundant_actions prunes already-animated and already-stacking manland animations" do
    animate_ab = %{
      id: {:line, 2},
      text:
        "{1}: Blinkmoth Nexus becomes a 2/3 test artifact creature with flying this turn. It's still a land."
    }

    pump_ab = %{
      id: {:line, 3},
      text: "{1}, {T}: Target allied construct gets +2/+3 this turn."
    }

    ravine_ab = %{
      id: {:line, 2},
      text:
        "{2}{R}{G}: Until end of turn, Raging Ravine becomes a 3/3 red and green Elemental creature with \"Whenever this creature attacks, put a test marker on it.\""
    }

    # Case 1: Already a creature -> prune animate, keep targeted pump
    animated_nexus =
      card(701, "Blinkmoth Nexus",
        zone: :battlefield,
        types: [:land, :artifact, :creature],
        power: 1,
        toughness: 1,
        abilities: [animate_ab, pump_ab]
      )

    proj_animated = base_proj(%{battlefield: [animated_nexus]})

    legal_1 = [
      :pass_priority,
      {:activate_ability, 701, {:line, 2}},
      {:activate_ability, 701, {:line, 3}}
    ]

    assert ActionDedup.prune_redundant_actions(legal_1, proj_animated) == [
             :pass_priority,
             {:activate_ability, 701, {:line, 3}}
           ]

    # Case 2: Not yet a creature, but animate ability already on the stack -> prune & SmartPass auto-passes
    land_nexus =
      card(702, "Blinkmoth Nexus",
        zone: :battlefield,
        types: [:land],
        abilities: [animate_ab, pump_ab]
      )

    stack_anim = %{
      object_id: 999,
      name: "Blinkmoth Nexus",
      controller_id: "seat1",
      stack_info: %{
        kind: :activated,
        source: %{object_id: 702, name: "Blinkmoth Nexus"},
        ability_id: {:line, 2},
        rules_text: animate_ab.text
      }
    }

    proj_stacking = base_proj(%{battlefield: [land_nexus], stack: [stack_anim]})
    legal_2 = [:pass_priority, {:activate_ability, 702, {:line, 2}}]

    assert ActionDedup.prune_redundant_actions(legal_2, proj_stacking) == [:pass_priority]
    assert SmartPass.auto_pass?(proj_stacking, "seat1", legal_2, true) == true

    # Case 3: Multi-trigger manland ("whenever") is preserved even when already animated
    animated_ravine =
      card(703, "Raging Ravine",
        zone: :battlefield,
        types: [:land, :creature],
        power: 3,
        toughness: 3,
        abilities: [ravine_ab]
      )

    proj_ravine = base_proj(%{battlefield: [animated_ravine]})
    legal_3 = [:pass_priority, {:activate_ability, 703, {:line, 2}}]
    assert ActionDedup.prune_redundant_actions(legal_3, proj_ravine) == legal_3
  end

  test "ActionDedup prunes redundant single-creature re-equip and unpayable unsure casts while preserving Affinity/Morph" do
    equip_ab = %{id: {:line, 1}, text: "Equip {2}"}

    jitte =
      card(801, "Umezawa's Jitte",
        zone: :battlefield,
        types: [:artifact],
        subtypes: ["Equipment"],
        attached_to: 802,
        abilities: [equip_ab]
      )

    kami =
      card(802, "Kami of Ancient Law",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2
      )

    bob =
      card(803, "Dark Confidant", zone: :battlefield, types: [:creature], power: 2, toughness: 1)

    # Only 1 creature (already equipped) -> prune Equip
    proj_one = base_proj(%{battlefield: [jitte, kami]})

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 801, {:line, 1}}],
             proj_one
           ) ==
             [:pass_priority]

    # 2 creatures -> keep Equip so equipment can move
    proj_two = base_proj(%{battlefield: [jitte, kami, bob]})

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 801, {:line, 1}}],
             proj_two
           ) ==
             [:pass_priority, {:activate_ability, 801, {:line, 1}}]

    # Unpayable unsure casts pruned, Affinity & Morph preserved (base_proj has 2 untapped lands)
    vengeance =
      card(901, "Akroma's Vengeance",
        zone: :hand,
        types: [:sorcery],
        mana_cost: %{generic: 4, W: 2}
      )

    solifuge =
      card(902, "Giant Solifuge",
        zone: :hand,
        types: [:creature],
        mana_cost: %{{:hybrid, :R, :G} => 2, generic: 2}
      )

    enforcer =
      card(903, "Myr Enforcer",
        zone: :hand,
        types: [:artifact, :creature],
        mana_cost: %{generic: 7},
        keywords: [:affinity]
      )

    angel =
      card(904, "Exalted Angel", zone: :hand, types: [:creature], mana_cost: %{generic: 4, W: 2})

    proj_hand =
      put_in(base_proj(), [:players, "seat1", :hand], [vengeance, solifuge, enforcer, angel])

    unsure = [
      {:cast_spell, 901, %{}},
      {:cast_spell, 902, %{}},
      {:cast_spell, 903, %{}},
      {:cast_spell, 904, %{using: :morph}}
    ]

    legal = [:pass_priority | unsure]

    assert ActionDedup.prune_unpayable_unsure(legal, unsure, proj_hand, "seat1") == [
             :pass_priority,
             {:cast_spell, 903, %{}},
             {:cast_spell, 904, %{using: :morph}}
           ]
  end

  test "DecisionClient handles free Cascade casts, Jace Brainstorm put-backs, double-X caps, clean Pay labels, and summoning-sick Legend rule" do
    test_pid = self()

    http_fun = fn _endpoint, _headers, body ->
      decoded = JSON.decode!(body)
      send(test_pid, {:prompt_payload, decoded})

      answers =
        Map.new(decoded["questions"], fn
          {qkey, %{"type" => "noul"}} ->
            {qkey, %{"noul" => 0.85}}

          {qkey, %{"type" => "score"}} ->
            {qkey, %{"score" => 3.0}}

          {qkey, %{"type" => "choice", "criteria" => criteria}} ->
            {picked_key, _} =
              Enum.find(criteria, fn {_k, desc} ->
                String.contains?(desc, "FOR FREE") or String.contains?(desc, "Pay 2 life")
              end) || hd(Map.to_list(criteria))

            probs =
              Map.new(criteria, fn {k, _} -> {k, if(k == picked_key, do: 0.9, else: 0.1)} end)

            {qkey, %{"choice" => picked_key, "probabilities" => probs}}
        end)

      {:ok, {200, [], JSON.encode!(%{"answers" => answers, "usage" => %{"input_tokens" => 200}})}}
    end

    ctx = DecisionClient.new_ctx(backend: :gemini, api_key: "k", http_fun: http_fun)

    # 1. Cascade free cast (without_paying?: true) marks FOR FREE and strips {B}{R}{G} cost
    thrinax =
      card(501, "Sprouting Thrinax",
        zone: :exile,
        types: [:creature],
        mana_cost: %{B: 1, R: 1, G: 1},
        power: 3,
        toughness: 3
      )

    {{:cast, 501}, cascade_trace, ctx} =
      DecisionClient.answer_prompt(
        base_proj(),
        %{
          kind: :choose_cast_from_exile,
          message: "Choose an exiled card to cast or finish.",
          options: %{cards: [thrinax], without_paying?: true}
        },
        [],
        ctx
      )

    assert cascade_trace.headline == "Cast Sprouting Thrinax (free)"
    assert_received {:prompt_payload, cascade_payload}
    exile_q = cascade_payload["questions"]["exile_cast"]
    assert exile_q["instructions"] =~ "FOR FREE"

    assert Enum.any?(
             Map.values(exile_q["criteria"]),
             &(&1 =~ "FOR FREE" and not (&1 =~ "{B}{R}{G}"))
           )

    # 2. Jace Brainstorm put-back uses sequential conditioned choices & explains cards LEAVE your hand
    h1 = card(510, "Plains", zone: :hand, types: [:land])
    h2 = card(511, "Jace, the Mind Sculptor", zone: :hand, types: [:planeswalker])
    h3 = card(512, "Baneslayer Angel", zone: :hand, types: [:creature])

    {bs_ids, bs_trace, ctx} =
      DecisionClient.answer_prompt(
        base_proj(),
        %{
          kind: :choose_objects,
          message:
            "Gemini Decision: Choose 2 cards to put on top of your library, top card first.",
          options: %{candidates: [h1, h2, h3], min: 2, max: 2}
        },
        [],
        ctx
      )

    assert length(bs_ids) == 2
    assert length(Enum.uniq(bs_ids)) == 2
    assert bs_trace.headline =~ "Put back "
    assert_received {:prompt_payload, bs_payload_1}
    assert bs_payload_1["questions"]["choose_obj_1"]["instructions"] =~ "LEAVE your hand"
    assert_received {:prompt_payload, bs_payload_2}
    assert bs_payload_2["input"] =~ "ALREADY COMMITTED CARDS"

    # 3. Decree of Justice {X}{X}{2}{W}{W} with 6 lands caps X at 1 (never offers unaffordable X = 2..6)
    decree =
      card(520, "Decree of Justice",
        zone: :stack,
        types: [:sorcery],
        mana_cost: %{X: 2, generic: 2, W: 2}
      )

    six_lands =
      for i <- 1..6 do
        card(600 + i, "Plains",
          zone: :battlefield,
          types: [:land],
          subtypes: ["Plains"],
          supertypes: [:basic]
        )
      end

    proj_6 = base_proj(%{battlefield: six_lands, stack: [decree]})

    {_x, _x_trace, ctx} =
      DecisionClient.answer_prompt(
        proj_6,
        %{
          kind: :choose_x,
          message: "Choose value for X for Decree of Justice.",
          options: %{source_object_id: 520, source_name: "Decree of Justice", min: 0}
        },
        [],
        ctx
      )

    assert_received {:prompt_payload, x_payload}

    assert Map.values(x_payload["questions"]["x_val"]["criteria"]) |> Enum.sort() == [
             "X = 0",
             "X = 1"
           ]

    # 4. Shockland pay_optional_cost avoids "Pay Pay 2 life"
    {true, shock_trace, ctx} =
      DecisionClient.answer_prompt(
        base_proj(),
        %{kind: :pay_optional_cost, message: "Pay 2 life?", options: %{cost_text: "Pay 2 life"}},
        [],
        ctx
      )

    assert shock_trace.headline == "Pay 2 life"
    assert_received {:prompt_payload, _}

    # 5. Legend rule shows summoning sickness on battlefield copies & auto-keeps identical copies
    iso_ready =
      card(701, "Isamaru, Hound of Konda",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        summoning_sick?: false
      )

    iso_sick =
      card(702, "Isamaru, Hound of Konda",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        summoning_sick?: true
      )

    proj_leg = base_proj(%{battlefield: [iso_ready, iso_sick]})

    {_kept, _leg_trace, ctx} =
      DecisionClient.answer_prompt(
        proj_leg,
        %{kind: :legend_rule, message: "Keep one", options: %{candidates: [iso_ready, iso_sick]}},
        [],
        ctx
      )

    assert_received {:prompt_payload, leg_payload}
    assert Enum.any?(Map.values(leg_payload["questions"]["legend"]["criteria"]), &(&1 =~ "sick"))

    # Identical copies skip API call cleanly
    iso_dup =
      card(703, "Isamaru, Hound of Konda",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        summoning_sick?: false
      )

    proj_dup = base_proj(%{battlefield: [iso_ready, iso_dup]})

    {701, nil, _ctx} =
      DecisionClient.answer_prompt(
        proj_dup,
        %{kind: :legend_rule, message: "Keep one", options: %{candidates: [iso_ready, iso_dup]}},
        [],
        ctx
      )
  end

  test "ModelContext and ActionDedup flag sacrifice mana, painland lethal damage, clean combat targets, and Convoke/Delve bounds" do
    # 1. Sacrifice-for-mana (Skirk Prospector) excluded from regular untapped mana + cast warning
    tapped_mtn =
      card(801, "Mountain",
        zone: :battlefield,
        types: [:land],
        supertypes: [:basic],
        subtypes: ["Mountain"],
        tapped?: true,
        abilities: [%{id: 1, text: "{T}: Add {R}."}]
      )

    prospector_bf =
      card(802, "Skirk Prospector",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 1,
        abilities: [%{id: 1, text: "Sacrifice a test creature: Add {R}."}]
      )

    prospector_hand =
      card(803, "Skirk Prospector",
        zone: :hand,
        types: [:creature],
        mana_cost: %{R: 1}
      )

    proj_sac =
      base_proj(%{battlefield: [tapped_mtn, prospector_bf]})
      |> put_in([:players, "seat1", :hand], [prospector_hand])

    assert ModelContext.format_untapped_mana(proj_sac, "seat1") ==
             "0 (+ sacrifice mana: R via Skirk Prospector)"

    [{_act, sac_api, _pretty}] =
      ActionDedup.dedup_legal_actions([{:cast_spell, 803, %{}}], proj_sac, fn _, _ -> "Cast" end)

    assert sac_api =~ "[requires sacrificing a mana source]"

    # 2. Painlands tagged with * (=1 life) and lethal warning at 2 life
    caves1 =
      card(810, "Caves of Koilos",
        zone: :battlefield,
        types: [:land],
        abilities: [
          %{id: 1, text: "{T}: Add {C}."},
          %{id: 2, text: "{T}: Add {W} / {B}. Caves of Koilos deals 1 damage to you."}
        ]
      )

    caves2 = %{caves1 | object_id: 811}

    hand_of_honor =
      card(812, "Hand of Honor", zone: :hand, types: [:creature], mana_cost: %{W: 2})

    proj_pain =
      base_proj(%{battlefield: [caves1, caves2]})
      |> put_in([:players, "seat1", :life], 2)
      |> put_in([:players, "seat1", :hand], [hand_of_honor])

    assert ModelContext.format_untapped_mana(proj_pain, "seat1") ==
             "2 (2x[W*/B*/C], *=1 life)"

    [{_act, pain_api, _pretty}] =
      ActionDedup.dedup_legal_actions([{:cast_spell, 812, %{}}], proj_pain, fn _, _ -> "Cast" end)

    assert pain_api =~ "WARNING: requires 2 painland life — LETHAL at 2 life!"

    # 3. COMBAT formats %{kind: :player, player_id: ...} cleanly instead of inspect/1
    attacker =
      card(820, "Goblin Bushwhacker",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        tapped?: true
      )

    proj_combat =
      base_proj(%{
        battlefield: [attacker],
        combat: %{
          attackers: [
            %{
              attacker_id: 820,
              defending: %{kind: :player, player_id: "seat1"},
              blockers: []
            }
          ]
        }
      })

    combat_view = ModelContext.format_view(proj_combat, %{}, [])
    assert combat_view =~ "Goblin Bushwhacker 2/2 -> seat1 (YOU) (unblocked)"
    refute combat_view =~ "%{kind:"

    # 4. Convoke & Delve affordability pruning in ActionDedup
    stoke =
      card(830, "Stoke the Flames",
        zone: :hand,
        types: [:instant],
        mana_cost: %{generic: 2, R: 2},
        keywords: [:convoke]
      )

    dig =
      card(831, "Dig Through Time",
        zone: :hand,
        types: [:instant],
        mana_cost: %{generic: 6, U: 2},
        keywords: [:delve]
      )

    proj_cd =
      base_proj()
      |> put_in([:players, "seat1", :hand], [stoke, dig])
      |> put_in([:players, "seat1", :graveyard], [])

    # base_proj has 2 untapped lands, 0 creatures, 0 gy -> both Stoke (4 > 2+0) and Dig (8 > 2+0) pruned
    unsure = [{:cast_spell, 830, %{}}, {:cast_spell, 831, %{}}]

    assert ActionDedup.prune_unpayable_unsure([:pass_priority | unsure], unsure, proj_cd, "seat1") ==
             [:pass_priority]
  end

  test "Iteration 1: mulligan counts, combat damage trample/multi-block, trigger ordering, symmetric attackers, target dedup, and SmartPass refinements" do
    test_pid = self()

    http_fun = fn _endpoint, _headers, body ->
      decoded = JSON.decode!(body)
      send(test_pid, {:iter1_req, decoded})

      answers =
        Map.new(decoded["questions"], fn
          {qkey, %{"type" => "noul"}} ->
            {qkey, %{"noul" => 0.72}}

          {qkey, %{"type" => "choice", "criteria" => criteria}} ->
            {picked_key, _} =
              Enum.find(criteria, fn {_k, desc} -> String.contains?(desc, "trample 3") end) ||
                Enum.min_by(criteria, &elem(&1, 0))

            probs =
              Map.new(criteria, fn {k, _} ->
                {k, if(k == picked_key, do: 0.9, else: 0.1 / max(map_size(criteria) - 1, 1))}
              end)

            {qkey, %{"choice" => picked_key, "probabilities" => probs}}
        end)

      {:ok, {200, [], JSON.encode!(%{"answers" => answers, "usage" => %{"input_tokens" => 150}})}}
    end

    ctx = DecisionClient.new_ctx(backend: :gemini, api_key: "k", http_fun: http_fun)

    # 1. Mulligan reads :mulligans_taken & :hand_size and reports PLAY/DRAW accurately
    mull_proj = base_proj(%{turn_number: 0, turn_order: ["seat2", "seat1"]})

    {:keep, mull_trace, ctx} =
      DecisionClient.answer_prompt(
        mull_proj,
        %{
          kind: :mulligan_decision,
          message: "Keep 6-card hand or take a mulligan?",
          options: %{choices: [:keep, :mulligan], mulligans_taken: 1, hand_size: 6}
        },
        [],
        ctx
      )

    assert mull_trace.headline == "Keep (6 cards)"
    assert_received {:iter1_req, mull_payload}
    mull_inst = mull_payload["questions"]["keep_hand"]["instructions"]
    assert mull_inst =~ "on the DRAW"
    assert mull_inst =~ "1 mulligan"
    assert mull_inst =~ "6 cards"
    assert mull_inst =~ "5 cards"

    # 2. :assign_combat_damage handles Trample overflow properly (no 0-trample heuristic fallback!)
    rhino =
      card(901, "Siege Rhino",
        zone: :battlefield,
        types: [:creature],
        power: 4,
        toughness: 5,
        keywords: [:trample]
      )

    monk =
      card(902, "Monk Token",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 1,
        toughness: 1
      )

    dmg_proj = base_proj(%{battlefield: [rhino, monk]})

    {dmg_ans, dmg_trace, ctx} =
      DecisionClient.answer_prompt(
        dmg_proj,
        %{
          kind: :assign_combat_damage,
          message: "Assign combat damage.",
          options: %{
            attackers: %{
              901 => %{
                power: 4,
                blockers: [902],
                trample?: true,
                attack_target: {:player, "seat2"},
                lethal: %{902 => 1}
              }
            }
          }
        },
        [],
        ctx
      )

    assert dmg_trace.fallback? == false
    assert dmg_ans == %{901 => %{902 => 1, {:player, "seat2"} => 3}}
    assert_received {:iter1_req, _}

    # 3. :order_triggers auto-orders identical triggers and routes distinct triggers to model
    assert {:ok, [1, 2]} ==
             SmartPass.trivial_prompt_answer(%{
               kind: :order_triggers,
               options: %{
                 trigger_ids: [1, 2],
                 triggers: [
                   %{
                     id: 1,
                     source_name: "Kessig Flamebreather",
                     text: "Deals 1 damage",
                     modes: []
                   },
                   %{
                     id: 2,
                     source_name: "Kessig Flamebreather",
                     text: "Deals 1 damage",
                     modes: []
                   }
                 ]
               }
             })

    {trig_order, trig_trace, ctx} =
      DecisionClient.answer_prompt(
        base_proj(),
        %{
          kind: :order_triggers,
          message: "Order triggers",
          options: %{
            trigger_ids: [10, 20],
            triggers: [
              %{
                id: 10,
                source_name: "Monastery Mentor",
                text: "Create a 1/1 Monk token",
                modes: []
              },
              %{id: 20, source_name: "Monastery Swiftspear", text: "Prowess", modes: []}
            ]
          }
        },
        [],
        ctx
      )

    assert trig_trace.fallback? == false
    assert Enum.sort(trig_order) == [10, 20]
    assert_received {:iter1_req, _}

    # 4. Target deduplication collapses identical opponent creatures
    ape1 =
      card(910, "Kird Ape",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 2,
        toughness: 3
      )

    ape2 =
      card(911, "Kird Ape",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 2,
        toughness: 3
      )

    tgt_proj = base_proj(%{battlefield: [ape1, ape2]})

    {_tgts, tgt_trace, _ctx} =
      DecisionClient.answer_prompt(
        tgt_proj,
        %{
          kind: :choose_targets,
          message: "Choose target",
          options: %{
            legal_targets: [{:object, 910}, {:object, 911}, {:player, "seat2"}],
            min_targets: 1,
            max_targets: 1,
            description: "Deal 3 damage to any target"
          }
        },
        [],
        ctx
      )

    assert length(tgt_trace.options) == 2
    assert_received {:iter1_req, tgt_payload}

    assert Enum.any?(
             Map.values(tgt_payload["questions"]["target"]["criteria"]),
             &(&1 =~ "2 identical copies")
           )

    # 5. CoordinatedDecision deduplicates symmetric attackers & reports trample damage accurately
    chief1 =
      card(920, "Goblin Chieftain",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 3,
        toughness: 3
      )

    chief2 =
      card(921, "Goblin Chieftain",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 3,
        toughness: 3
      )

    vis =
      card(922, "Elvish Visionary",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 1,
        toughness: 1
      )

    blk_proj = base_proj(%{battlefield: [chief1, chief2, vis]})

    {:joint, blk_plans} = CoordinatedDecision.plan_blockers(blk_proj, [922], [920, 921])

    # Only 2 unique plans: No blocks OR block one Chieftain (not 3 with duplicate Chieftain options!)
    assert length(blk_plans) == 2

    # Trample overflow shown in block plan description
    trample_proj = base_proj(%{battlefield: [rhino, monk]})
    {:joint, trample_plans} = CoordinatedDecision.plan_blockers(trample_proj, [902], [901])
    assert Enum.any?(trample_plans, fn {_m, api, _p} -> api =~ "take 3 trample" end)

    # 6. ActionDedup prunes Wasteland with 0 opp nonbasics & pure counterspell with 0 opp spells on stack
    wasteland =
      card(930, "Wasteland",
        zone: :battlefield,
        types: [:land],
        abilities: [%{id: :w, text: "{T}, Sacrifice Wasteland: Destroy target nonbasic land."}]
      )

    opp_plains =
      card(931, "Plains",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:land],
        supertypes: [:basic]
      )

    cspell =
      card(932, "Counterspell",
        zone: :hand,
        types: [:instant],
        abilities: [%{id: :c, text: "Counter target spell."}]
      )

    own_stack_spell = %{
      object_id: 933,
      name: "Tolarian Terror",
      controller_id: "seat1",
      kind: :spell,
      stack_info: %{kind: :spell}
    }

    prune_proj =
      base_proj(%{battlefield: [wasteland, opp_plains], stack: [own_stack_spell]})
      |> put_in([:players, "seat1", :hand], [cspell])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 930, :w}, {:cast_spell, 932, %{}}],
             prune_proj
           ) == [:pass_priority]

    # 7. ModelContext reports Elvish Archdruid tribal mana, opponent untapped mana, and activate_ability source names
    archdruid =
      card(940, "Elvish Archdruid",
        zone: :battlefield,
        types: [:creature],
        subtypes: ["Elf", "Druid"],
        abilities: [%{id: 1, text: "{T}: Add {G} for each Elf you control."}]
      )

    elf2 =
      card(941, "Llanowar Elves",
        zone: :battlefield,
        types: [:creature],
        subtypes: ["Elf", "Druid"],
        tapped?: true
      )

    elf3 =
      card(942, "Nettle Sentinel",
        zone: :battlefield,
        types: [:creature],
        subtypes: ["Elf", "Warrior"],
        tapped?: true
      )

    elf_proj = base_proj(%{battlefield: [archdruid, elf2, elf3]})

    assert ModelContext.format_untapped_mana(elf_proj, "seat1") == "3 (3G)"
    assert ActionDedup.total_available_mana(elf_proj, "seat1") >= 3

    ev_view =
      ModelContext.format_view(
        elf_proj,
        %{},
        [
          %{type: :turn_started, turn_number: 4},
          %{type: :activate_ability, player_id: "seat1", source: %{name: "Elvish Archdruid"}}
        ]
      )

    assert ev_view =~ "seat1 activated Elvish Archdruid"
    assert ev_view =~ "Turn 6 (YOUR TURN)"
    assert ev_view =~ "seat2 (OPP): life=18 hand=5 lib=48 gy=1 untapped=0"

    # 8. SmartPass keeps upkeep open for Eternal Dragon and auto-yields own non-untap stack items
    dragon_gy =
      card(950, "Eternal Dragon",
        zone: :graveyard,
        types: [:creature],
        abilities: [
          %{
            id: :ret,
            text:
              "{3}{W}{W}: Return Eternal Dragon from your graveyard to your hand. Activate only during your upkeep."
          }
        ]
      )

    upkeep_proj =
      base_proj(%{phase: :beginning, step: :upkeep, stack: []})
      |> put_in([:players, "seat1", :graveyard], [dragon_gy])

    refute SmartPass.auto_pass?(
             upkeep_proj,
             "seat1",
             [:pass_priority, {:activate_ability, 950, :ret}],
             true
           )
  end

  test "Iteration 2: lethal block warnings, commuting triggers, opp postcombat SmartPass, post-attack manland & regen pruning, and compact spent-ETB/land obs" do
    # 1. Blocking plans warn LETHAL vs survival when facing lethal trample damage
    rhino =
      card(960, "Siege Rhino",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 4,
        toughness: 5,
        keywords: [:trample],
        abilities: [
          %{id: 1, text: "Trample"},
          %{
            id: 2,
            text: "When Siege Rhino enters, each opponent loses 3 life and you gain 3 life."
          }
        ]
      )

    seeker =
      card(961, "Seeker of the Way",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 2,
        toughness: 2
      )

    lethal_proj =
      base_proj(%{
        battlefield: [rhino, seeker],
        combat: %{
          attackers: [
            %{attacker_id: 960, defending: %{kind: :player, player_id: "seat1"}, blockers: []}
          ]
        }
      })
      |> put_in([:players, "seat1", :life], 3)

    {:joint, blk_plans} = CoordinatedDecision.plan_blockers(lethal_proj, [961], [960])

    assert Enum.any?(blk_plans, fn {m, api, _} ->
             map_size(m) == 0 and api =~ "LETHAL at 3 life! YOU LOSE"
           end)

    assert Enum.any?(blk_plans, fn {m, api, _} ->
             map_size(m) == 1 and api =~ "survives at 1 life"
           end)

    # 2. Purely commuting triggers (Prowess + Lifelink) auto-order cleanly
    assert {:ok, [1, 2, 3]} ==
             SmartPass.trivial_prompt_answer(%{
               kind: :order_triggers,
               options: %{
                 trigger_ids: [1, 2, 3],
                 triggers: [
                   %{id: 1, source_name: "Monastery Swiftspear", text: "Prowess", modes: []},
                   %{id: 2, source_name: "Seeker of the Way", text: "Prowess", modes: []},
                   %{
                     id: 3,
                     source_name: "Seeker of the Way",
                     text:
                       "Whenever you cast a noncreature spell, Seeker of the Way gains lifelink until end of turn.",
                     modes: []
                   }
                 ]
               }
             })

    # 3. SmartPass auto-passes non-active player's empty-stack postcombat_main
    opp_m2_proj =
      base_proj(%{
        active_player_id: "seat2",
        phase: :postcombat_main,
        step: :postcombat_main,
        stack: []
      })

    assert SmartPass.auto_pass?(
             opp_m2_proj,
             "seat1",
             [:pass_priority, {:cast_spell, 10, %{}}],
             true
           )

    # 4. ActionDedup prunes own postcombat manland animate, empty-stack Regenerate, and counterspell vs uncounterable spell
    colonnade =
      card(962, "Celestial Colonnade",
        zone: :battlefield,
        types: [:land],
        abilities: [
          %{
            id: :anim,
            text:
              "{3}{W}{U}: Until end of turn, Celestial Colonnade becomes a 4/4 white and blue Elemental creature with flying and vigilance."
          }
        ]
      )

    ezuri =
      card(963, "Ezuri, Renegade Leader",
        zone: :battlefield,
        types: [:creature],
        abilities: [%{id: :reg, text: "{G}: Regenerate another target Elf."}]
      )

    own_m2_proj =
      base_proj(%{
        battlefield: [colonnade, ezuri],
        phase: :postcombat_main,
        step: :postcombat_main,
        stack: []
      })

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 962, :anim}, {:activate_ability, 963, :reg}],
             own_m2_proj
           ) == [:pass_priority]

    stag = %{
      object_id: 964,
      name: "Great Sable Stag",
      controller_id: "seat2",
      kind: :spell,
      stack_info: %{kind: :spell},
      abilities: [%{id: 1, text: "This spell can't be countered."}]
    }

    leak =
      card(965, "Mana Leak",
        zone: :hand,
        types: [:instant],
        abilities: [%{id: 1, text: "Counter target spell unless its controller pays {3}."}]
      )

    stag_proj =
      base_proj(%{stack: [stag]})
      |> put_in([:players, "seat1", :hand], [leak])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 965, %{}}],
             stag_proj
           ) ==
             [:pass_priority]

    # 5. ModelContext strips spent ETB text on battlefield permanents and collapses multi-land decklist counts
    bf_view =
      ModelContext.format_view(
        lethal_proj,
        %{
          deck_name: "Test",
          deck_cards: [
            %{card: "Siege Rhino", count: 4},
            %{card: "Swamp", count: 2},
            %{card: "Forest", count: 2},
            %{card: "Sandsteppe Citadel", count: 4}
          ]
        },
        []
      )

    assert bf_view =~ "4x Siege Rhino, 8x lands"
    assert bf_view =~ "Siege Rhino (creature 4/5) — Trample"
    refute bf_view =~ "When Siege Rhino enters, each opponent loses 3 life"
  end

  test "Iteration 3: phase-out/buff-aura pruning, zero-blocker declare_attackers auto-pass, compact priority view, and Jitte legend tags" do
    # 1. Rainbow Efreet phasing pruned on empty stack without Disk, preserved with Disk or removal on stack
    efreet =
      card(970, "Rainbow Efreet",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 1,
        abilities: [%{id: :phase, text: "{U}{U}: Rainbow Efreet phases out."}]
      )

    disk =
      card(971, "Nevinyrral's Disk",
        zone: :battlefield,
        types: [:artifact],
        abilities: [
          %{id: :wipe, text: "{1}, {T}: Destroy all artifacts, creatures, and enchantments."}
        ]
      )

    empty_no_disk =
      base_proj(%{battlefield: [efreet], phase: :ending, step: :end_step, stack: []})

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 970, :phase}],
             empty_no_disk
           ) == [:pass_priority]

    with_disk =
      base_proj(%{battlefield: [efreet, disk], phase: :ending, step: :end_step, stack: []})

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 970, :phase}],
             with_disk
           ) == [:pass_priority, {:activate_ability, 970, :phase}]

    # 2. Pure buff Aura (Empyrial Armor) pruned when caster controls 0 creatures
    armor =
      card(972, "Empyrial Armor",
        zone: :hand,
        types: [:enchantment],
        subtypes: ["Aura"],
        abilities: [
          %{id: 1, text: "Enchant creature"},
          %{id: 2, text: "Enchanted creature gets +1/+1 for each card in your hand."}
        ]
      )

    opp_efreet = %{efreet | object_id: 973, controller_id: "seat2"}

    no_my_creatures =
      base_proj(%{battlefield: [opp_efreet]})
      |> put_in([:players, "seat1", :hand], [armor])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 972, %{}}],
             no_my_creatures
           ) == [:pass_priority]

    # 3. SmartPass auto-passes declare_attackers when defender has 0 untapped creatures (preserving blocker creators)
    attacker =
      card(974, "Monastery Swiftspear",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 2,
        tapped?: true
      )

    bolt =
      card(975, "Lightning Bolt",
        zone: :hand,
        controller_id: "seat2",
        types: [:instant],
        abilities: [%{id: 1, text: "Lightning Bolt deals 3 damage to any target."}]
      )

    colonnade =
      card(976, "Celestial Colonnade",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:land],
        abilities: [
          %{
            id: :anim,
            text: "{3}{W}{U}: Until end of turn, Celestial Colonnade becomes a 4/4 creature."
          }
        ]
      )

    da_no_blockers =
      base_proj(%{
        active_player_id: "seat1",
        phase: :combat,
        step: :declare_attackers,
        combat: %{attackers: [%{attacker_id: 974, blockers: []}]},
        battlefield: [attacker, colonnade]
      })
      |> put_in([:players, "seat2", :hand], [bolt])

    # Active player auto-passes declare_attackers (still gets declare_blockers right after)
    assert SmartPass.auto_pass?(
             da_no_blockers,
             "seat1",
             [:pass_priority, {:cast_spell, 975, %{}}],
             true
           )

    # Defender with only Lightning Bolt auto-passes declare_attackers (still gets declare_blockers before damage)
    assert SmartPass.auto_pass?(
             da_no_blockers,
             "seat2",
             [:pass_priority, {:cast_spell, 975, %{}}],
             true
           )

    # Defender with Celestial Colonnade animation KEEPS declare_attackers priority to animate a blocker!
    refute SmartPass.auto_pass?(
             da_no_blockers,
             "seat2",
             [:pass_priority, {:activate_ability, 976, :anim}],
             true
           )

    # 4. ModelContext omits "Remaining in your library" when include_my_library?: false
    deck_ctx = %{
      deck_name: "Jeskai",
      deck_strategy: "Tempo plan",
      deck_cards: [%{card: "Lightning Strike", count: 4}],
      opponent_deck_name: "Abzan",
      opponent_deck_strategy: "Midrange plan",
      opponent_deck_cards: [%{card: "Siege Rhino", count: 4}],
      include_my_library?: false
    }

    compact_obs = ModelContext.format_view(base_proj(), deck_ctx, [])
    assert compact_obs =~ "Your deck (Jeskai): Tempo plan"
    refute compact_obs =~ "Remaining in your library"
    assert compact_obs =~ "Opponent unseen"

    # 5. Legend rule labels include counter counts and equipped tag (e.g. Umezawa's Jitte)
    jitte_charged =
      card(980, "Umezawa's Jitte",
        zone: :battlefield,
        types: [:artifact],
        subtypes: ["Equipment"],
        counters: %{charge: 2},
        attached_to: 974
      )

    jitte_fresh =
      card(981, "Umezawa's Jitte",
        zone: :battlefield,
        types: [:artifact],
        subtypes: ["Equipment"],
        counters: %{}
      )

    test_pid = self()

    http_fun = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:jitte_payload, payload})
      {qkey, qdef} = Enum.at(payload["questions"], 0)
      first_opt = qdef["criteria"] |> Map.keys() |> Enum.sort() |> hd()

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 50},
          "answers" => %{
            qkey => %{
              "choice" => first_opt,
              "probabilities" => one_hot(qdef["criteria"], first_opt)
            }
          }
        })}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: http_fun)
    proj_jitte = base_proj(%{battlefield: [attacker, jitte_charged, jitte_fresh]})

    {_kept, jitte_trace, _ctx} =
      DecisionClient.answer_prompt(
        proj_jitte,
        %{
          kind: :legend_rule,
          message: "Keep one Jitte",
          options: %{candidates: [jitte_charged, jitte_fresh]}
        },
        [],
        ctx
      )

    assert_received {:jitte_payload, _}
    labels = Enum.map(jitte_trace.options, & &1.label)
    assert Enum.any?(labels, &(&1 =~ "2x charge" and &1 =~ "equipped"))
    assert length(Enum.uniq(labels)) == 2
  end

  test "Iteration 4: empty-board removal pruning, divide_among_targets handler, Prowess stack filter, and distinct target/attacker labels" do
    # 1. Pure targeted removal (Terminate) pruned when opponent controls 0 creatures
    own_beast =
      card(990, "Beast Token",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 3,
        toughness: 3
      )

    terminate =
      card(991, "Terminate",
        zone: :hand,
        controller_id: "seat1",
        types: [:instant],
        abilities: [%{id: 1, text: "Destroy target creature. It can't be regenerated."}]
      )

    no_opp_creatures =
      base_proj(%{battlefield: [own_beast]})
      |> put_in([:players, "seat1", :hand], [terminate])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 991, %{}}],
             no_opp_creatures
           ) == [:pass_priority]

    # Preserved when opponent DOES control a creature
    opp_angel =
      card(992, "Baneslayer Angel",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 5,
        toughness: 5
      )

    with_opp_creature =
      base_proj(%{battlefield: [own_beast, opp_angel]})
      |> put_in([:players, "seat1", :hand], [terminate])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 991, %{}}],
             with_opp_creature
           ) == [:pass_priority, {:cast_spell, 991, %{}}]

    # 2. Prowess trigger on stack does not wake up Rakshasa Deathdealer pump/regen
    rakshasa =
      card(993, "Rakshasa Deathdealer",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{id: :pump, text: "{B}{G}: Rakshasa Deathdealer gets +2/+2 until end of turn."},
          %{id: :reg, text: "{B}{G}: Regenerate Rakshasa Deathdealer."}
        ]
      )

    prowess_stk = %{
      object_id: 994,
      name: "Prowess",
      controller_id: "seat2",
      kind: :ability,
      stack_info: %{kind: :triggered, text: "Prowess"}
    }

    opp_prowess_proj =
      base_proj(%{
        active_player_id: "seat2",
        phase: :precombat_main,
        step: :precombat_main,
        battlefield: [rakshasa],
        stack: [prowess_stk]
      })

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 993, :pump}, {:activate_ability, 993, :reg}],
             opp_prowess_proj
           ) == [:pass_priority]

    # 3. SmartPass auto-answers trivial divide_among_targets (2 counters across 2 targets)
    assert {:ok, %{{:object, 1} => 1, {:object, 2} => 1}} ==
             SmartPass.trivial_prompt_answer(%{
               kind: :divide_among_targets,
               options: %{targets: [{:object, 1}, {:object, 2}], total: 2}
             })

    # Non-trivial divide_among_targets (3 across 2 targets) asks model via DecisionClient
    test_pid = self()

    http_fun = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:div_payload, payload})
      {qkey, qdef} = Enum.at(payload["questions"], 0)
      first_opt = qdef["criteria"] |> Map.keys() |> Enum.sort() |> hd()

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 60},
          "answers" => %{
            qkey => %{
              "choice" => first_opt,
              "probabilities" => one_hot(qdef["criteria"], first_opt)
            }
          }
        })}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: http_fun)
    proj_div = base_proj(%{battlefield: [own_beast, opp_angel]})

    {div_map, div_trace, _ctx} =
      DecisionClient.answer_prompt(
        proj_div,
        %{
          kind: :divide_among_targets,
          message: "Divide 3 among targets",
          options: %{targets: [{:object, 990}, {:object, 992}], total: 3}
        },
        [],
        ctx
      )

    assert_received {:div_payload, _}
    assert Enum.sum(Map.values(div_map)) == 3
    refute div_trace.fallback?

    # 4. CoordinatedDecision distinguishes same-name attackers with different P/T
    sw1 =
      card(995, "Monastery Swiftspear",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 2
      )

    sw2 =
      card(996, "Monastery Swiftspear",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 3
      )

    {:joint, atk_items} =
      CoordinatedDecision.plan_attackers(
        base_proj(%{battlefield: [sw1, sw2]}),
        [995, 996],
        [{:player, "seat2"}],
        fn _, _ -> "seat2" end
      )

    atk_labels = Enum.map(atk_items, &elem(&1, 2))
    assert length(Enum.uniq(atk_labels)) == length(atk_labels)
  end

  test "Iteration 5: anti-vote-splitting, color-aware unpayable pruning, Pacifism guard, mulligan summary, lethal attack/burn tags, and crackback warnings" do
    # 1. Color-aware prune_unpayable_unsure prunes Savannah Lions {W} when only R/G painlands are untapped
    karplusan =
      card(1001, "Karplusan Forest",
        zone: :battlefield,
        types: [:land],
        abilities: [
          %{id: 1, text: "{T}: Add {C}."},
          %{id: 2, text: "{T}: Add {R} or {G}. Karplusan Forest deals 1 damage to you."}
        ]
      )

    lions =
      card(1002, "Savannah Lions",
        zone: :hand,
        types: [:creature],
        mana_cost: %{W: 1}
      )

    bolt =
      card(1003, "Lightning Bolt",
        zone: :hand,
        types: [:instant],
        mana_cost: %{R: 1},
        abilities: [%{id: 1, text: "Lightning Bolt deals 3 damage to any target."}]
      )

    proj_rg =
      base_proj(%{battlefield: [karplusan, %{karplusan | object_id: 1004}]})
      |> put_in([:players, "seat1", :hand], [lions, bolt])

    assert ActionDedup.prune_unpayable_unsure(
             [:pass_priority, {:cast_spell, 1002, %{}}, {:cast_spell, 1003, %{}}],
             [{:cast_spell, 1002, %{}}, {:cast_spell, 1003, %{}}],
             proj_rg,
             "seat1"
           ) == [:pass_priority, {:cast_spell, 1003, %{}}]

    # 2. Pacifism pruned when opponent controls 0 creatures
    pacifism =
      card(1005, "Pacifism",
        zone: :hand,
        types: [:enchantment],
        subtypes: ["Aura"],
        abilities: [
          %{id: 1, text: "Enchant creature"},
          %{id: 2, text: "Enchanted creature can't attack or block."}
        ]
      )

    my_cat =
      card(1006, "Savannah Lions",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 2,
        toughness: 1
      )

    proj_pac =
      base_proj(%{battlefield: [my_cat]})
      |> put_in([:players, "seat1", :hand], [pacifism])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 1005, %{}}],
             proj_pac
           ) == [:pass_priority]

    # 3. Opening-hand mulligan summary flags 1-land / color-screwed 7-card hands
    mtn =
      card(1007, "Mountain",
        zone: :hand,
        types: [:land],
        subtypes: ["Mountain"],
        abilities: [%{id: 1, text: "{T}: Add {R}."}]
      )

    mull_proj =
      base_proj(%{turn_number: 0})
      |> put_in([:players, "seat1", :hand], [
        mtn,
        lions,
        %{lions | object_id: 1008},
        %{lions | object_id: 1009},
        %{lions | object_id: 1010},
        %{lions | object_id: 1011},
        %{lions | object_id: 1012}
      ])

    mull_obs = ModelContext.format_view(mull_proj, %{mulligan_summary?: true}, [])
    assert mull_obs =~ "OPENING HAND SUMMARY: 1/7 lands"
    assert mull_obs =~ "MISSING early colors: W"
    assert mull_obs =~ "1-land 7-card hand"

    # 4. CoordinatedDecision annotates lethal attacks & crackback lethal risk + Face-down 2/2 morph
    big_atk =
      card(1013, "Siege Rhino",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 4,
        toughness: 5
      )

    lethal_atk_proj =
      base_proj(%{battlefield: [big_atk]})
      |> put_in([:players, "seat2", :life], 4)

    {:joint, lethal_items} =
      CoordinatedDecision.plan_attackers(
        lethal_atk_proj,
        [1013],
        [{:player, "seat2"}],
        fn _, _ -> "seat2" end,
        tactical_hints?: true
      )

    assert Enum.any?(lethal_items, fn {_a, api, _p} ->
             api =~ "LETHAL at 4 life! WINS THE GAME"
           end)

    opp_crack =
      card(1014, "Baneslayer Angel",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 5,
        toughness: 5,
        tapped?: true
      )

    crackback_proj =
      base_proj(%{battlefield: [big_atk, opp_crack]})
      |> put_in([:players, "seat1", :life], 5)
      |> put_in([:players, "seat2", :life], 20)

    {:joint, cb_items} =
      CoordinatedDecision.plan_attackers(
        crackback_proj,
        [1013],
        [{:player, "seat2"}],
        fn _, _ -> "seat2" end,
        tactical_hints?: true,
        crackback_hint?: true
      )

    assert Enum.any?(cb_items, fn {_a, api, _p} -> api =~ "lethal crackback at 5 life" end)

    # 5. Anti-vote-splitting overrides :pass_priority when sum(non-pass) > pass & p_pass < 0.50
    counter1 =
      card(1015, "Counterspell",
        zone: :hand,
        types: [:instant],
        mana_cost: %{U: 2},
        abilities: [%{id: 1, text: "Counter target spell."}]
      )

    counter2 =
      card(1016, "Forbid",
        zone: :hand,
        types: [:instant],
        mana_cost: %{U: 2, generic: 1},
        abilities: [%{id: 1, text: "Counter target spell."}]
      )

    opp_spell = %{
      object_id: 1017,
      name: "Soltari Priest",
      controller_id: "seat2",
      kind: :spell,
      stack_info: %{kind: :spell},
      abilities: []
    }

    split_proj =
      base_proj(%{stack: [opp_spell]})
      |> put_in([:players, "seat1", :hand], [counter1, counter2])

    split_http = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)

      probs =
        Map.new(crit, fn {k, desc} ->
          cond do
            desc =~ "Pass priority" -> {k, 0.40}
            desc =~ "Counterspell" -> {k, 0.34}
            true -> {k, 0.26}
          end
        end)

      {pass_k, _} = Enum.find(crit, fn {_k, d} -> d =~ "Pass priority" end)

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 80},
          "answers" => %{qkey => %{"choice" => pass_k, "probabilities" => probs}}
        })}}
    end

    ctx_on =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: split_http,
        anti_vote_split?: true
      )

    {chosen_on, _tr_on, _} =
      DecisionClient.choose_action(
        split_proj,
        [:pass_priority, {:cast_spell, 1015, %{}}, {:cast_spell, 1016, %{}}],
        [],
        ctx_on
      )

    assert chosen_on == {:cast_spell, 1015, %{}}

    ctx_off =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: split_http,
        anti_vote_split?: false
      )

    {chosen_off, _tr_off, _} =
      DecisionClient.choose_action(
        split_proj,
        [:pass_priority, {:cast_spell, 1015, %{}}, {:cast_spell, 1016, %{}}],
        [],
        ctx_off
      )

    assert chosen_off == :pass_priority
  end

  test "Iteration 6: menace blocking, combat trade outcome simulation (first/double strike, indestructible), Dive Down & empty-hand Thoughtseize pruning" do
    # 1. Menace attacker with only 1 potential blocker auto-resolves to empty blocks
    nullpriest =
      card(1020, "Nullpriest of Oblivion",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 2,
        toughness: 1,
        keywords: [:lifelink, :menace]
      )

    druid =
      card(1021, "Druid of the Cowl",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 1,
        toughness: 3
      )

    druid2 = %{druid | object_id: 1022}

    assert {:auto, %{}} ==
             CoordinatedDecision.plan_blockers(
               base_proj(%{battlefield: [nullpriest, druid]}),
               [1021],
               [1020]
             )

    # With 2 blockers, ONLY empty blocks and double-block are legal (no illegal 1-blocker plan!)
    {:joint, menace_plans} =
      CoordinatedDecision.plan_blockers(
        base_proj(%{battlefield: [nullpriest, druid, druid2]}),
        [1021, 1022],
        [1020]
      )

    assert Enum.all?(menace_plans, fn {assigns, _api, _p} -> map_size(assigns) in [0, 2] end)
    assert Enum.any?(menace_plans, fn {_a, api, _p} -> api =~ "FREE KILL — yours survives" end)

    # 2. First strike & Indestructible combat math
    paladin =
      card(1023, "Paladin en-Vec",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 2,
        toughness: 2,
        keywords: [:first_strike]
      )

    bear =
      card(1024, "Grizzly Bears",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 2,
        toughness: 2
      )

    {:joint, fs_plans} =
      CoordinatedDecision.plan_blockers(
        base_proj(%{battlefield: [paladin, bear]}),
        [1024],
        [1023],
        combat_math?: true
      )

    assert Enum.any?(fs_plans, fn {_a, api, _p} -> api =~ "CHUMP — loses 1, attacker survives" end)

    # Double Strike + Indestructible (Zetalpa) counts 8 unblocked damage and marks indestructible chump!
    zetalpa =
      card(1025, "Zetalpa, Primal Dawn",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 4,
        toughness: 8,
        keywords: [:flying, :double_strike, :trample, :indestructible]
      )

    angel =
      card(1026, "Baneslayer Angel",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 5,
        toughness: 5,
        keywords: [:flying]
      )

    {:joint, zet_plans} =
      CoordinatedDecision.plan_blockers(
        base_proj(%{battlefield: [zetalpa, angel]}),
        [1026],
        [1025],
        combat_math?: true
      )

    assert Enum.any?(zet_plans, fn {_a, api, _p} -> api =~ "take 8 combat damage" end)
    assert Enum.any?(zet_plans, fn {_a, api, _p} -> api =~ "indestructible" end)

    # 3. Dive Down pruned on empty stack (no prowess), preserved on removal stack
    dive_down =
      card(1027, "Dive Down",
        zone: :hand,
        types: [:instant],
        abilities: [
          %{
            id: 1,
            text: "Target creature you control gets +0/+3 and gains hexproof until end of turn."
          }
        ]
      )

    empty_dive =
      base_proj(%{battlefield: [bear], stack: []})
      |> put_in([:players, "seat1", :hand], [dive_down])

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 1027, %{}}],
             empty_dive
           ) == [:pass_priority]

    # 4. Thoughtseize pruned when opponent hand is empty
    thoughtseize =
      card(1028, "Thoughtseize",
        zone: :hand,
        types: [:sorcery],
        abilities: [
          %{
            id: 1,
            text:
              "Target player reveals their hand. You choose a nonland card from it. That player discards that card. You lose 2 life."
          }
        ]
      )

    empty_opp_hand =
      base_proj()
      |> put_in([:players, "seat1", :hand], [thoughtseize])
      |> put_in([:players, "seat2", :hand], %{count: 0})

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 1028, %{}}],
             empty_opp_hand
           ) == [:pass_priority]

    # 5. Opponent end-step mana utilization cue & tapland/untapped land sequencing cue
    opt =
      card(1029, "Opt",
        zone: :hand,
        types: [:instant],
        abilities: [%{id: 1, text: "Scry 1. Draw a card."}]
      )

    tapland =
      card(1030, "Dismal Backwater",
        zone: :hand,
        types: [:land],
        abilities: [
          %{id: 1, text: "Dismal Backwater enters tapped."},
          %{id: 2, text: "{T}: Add {U} or {B}."}
        ]
      )

    island =
      card(1031, "Island",
        zone: :hand,
        types: [:land],
        subtypes: ["Island"],
        abilities: [%{id: 1, text: "{T}: Add {U}."}]
      )

    test_pid = self()

    capture_http = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:captured_payload, payload})
      {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
      first = crit |> Map.keys() |> Enum.sort() |> hd()

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 50},
          "answers" => %{qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}}
        })}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: capture_http)

    opp_end_proj =
      base_proj(%{active_player_id: "seat2", phase: :ending, step: :end_step, stack: []})
      |> put_in([:players, "seat1", :hand], [opt])

    DecisionClient.choose_action(
      opp_end_proj,
      [:pass_priority, {:cast_spell, 1029, %{}}],
      [],
      ctx
    )

    assert_received {:captured_payload, end_payload}
    assert end_payload["questions"]["action"]["instructions"] =~ "OPPONENT'S END STEP"

    tap_proj =
      base_proj(%{active_player_id: "seat1", phase: :precombat_main, step: :precombat_main})
      |> put_in([:players, "seat1", :hand], [tapland, island])

    DecisionClient.choose_action(
      tap_proj,
      [:pass_priority, {:play_land, 1030}, {:play_land, 1031}],
      [],
      ctx
    )

    assert_received {:captured_payload, tap_payload}
    assert tap_payload["questions"]["action"]["instructions"] =~ "enters-tapped land"
  end

  test "Iteration 8: attacker free-eat/evasive annotations, target kill/lethal math, soft counterspell open-mana math, and combat anti-vote-splitting" do
    # 1. Attacker plan flags free eat vs untapped larger blocker and guaranteed evasive damage
    bear =
      card(1040, "Grizzly Bears",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 2,
        toughness: 2
      )

    flyer =
      card(1041, "Mantis Rider",
        zone: :battlefield,
        controller_id: "seat1",
        types: [:creature],
        power: 3,
        toughness: 3,
        keywords: [:flying, :vigilance]
      )

    opp_rhino =
      card(1042, "Siege Rhino",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 4,
        toughness: 5
      )

    {:joint, atk_items} =
      CoordinatedDecision.plan_attackers(
        base_proj(%{battlefield: [bear, flyer, opp_rhino]}),
        [1040, 1041],
        [{:player, "seat2"}],
        fn _, _ -> "seat2" end,
        tactical_hints?: true
      )

    assert Enum.any?(atk_items, fn {_a, api, _p} -> api =~ "3 guaranteed evasive dmg" end)
    assert Enum.any?(atk_items, fn {_a, api, _p} -> api =~ "Grizzly Bears eaten free" end)

    # 2. Soft counterspell (Force Spike / Mana Leak) tags whether opponent can pay
    spike =
      card(1043, "Force Spike",
        zone: :hand,
        types: [:instant],
        mana_cost: %{U: 1},
        abilities: [%{id: 1, text: "Counter target spell unless its controller pays {1}."}]
      )

    opp_spell = %{
      object_id: 1044,
      name: "Soltari Monk",
      controller_id: "seat2",
      kind: :spell,
      stack_info: %{kind: :spell},
      abilities: []
    }

    opp_plains =
      card(1045, "Plains",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:land],
        subtypes: ["Plains"],
        tapped?: false,
        abilities: [%{id: 1, text: "{T}: Add {W}."}]
      )

    test_pid = self()

    cap_http = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:v8_payload, payload})
      {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
      first = crit |> Map.keys() |> Enum.sort() |> hd()

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 50},
          "answers" => %{qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}}
        })}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: cap_http)

    # Opponent tapped out -> HARD COUNTER!
    proj_tapped =
      base_proj(%{battlefield: [%{opp_plains | tapped?: true}], stack: [opp_spell]})
      |> put_in([:players, "seat1", :hand], [spike])

    DecisionClient.choose_action(
      proj_tapped,
      [:pass_priority, {:cast_spell, 1043, %{}}],
      [],
      ctx
    )

    assert_received {:v8_payload, p_hard}

    assert Enum.any?(
             Map.values(p_hard["questions"]["action"]["criteria"]),
             &(&1 =~ "HARD COUNTER")
           )

    # Opponent has 1 untapped Plains -> CAN pay {1}
    proj_open =
      base_proj(%{battlefield: [opp_plains], stack: [opp_spell]})
      |> put_in([:players, "seat1", :hand], [spike])

    DecisionClient.choose_action(
      proj_open,
      [:pass_priority, {:cast_spell, 1043, %{}}],
      [],
      ctx
    )

    assert_received {:v8_payload, p_open}

    assert Enum.any?(
             Map.values(p_open["questions"]["action"]["criteria"]),
             &(&1 =~ "CAN pay {1}")
           )

    # 3. Target kill/lethal math on Lightning Bolt (3 dmg)
    bolt_stk = %{
      object_id: 1046,
      name: "Lightning Bolt",
      controller_id: "seat1",
      kind: :spell,
      stack_info: %{kind: :spell, rules_text: "Lightning Bolt deals 3 damage to any target."},
      abilities: []
    }

    opp_gob =
      card(1047, "Goblin Guide",
        zone: :battlefield,
        controller_id: "seat2",
        types: [:creature],
        power: 2,
        toughness: 2
      )

    bolt_proj =
      base_proj(%{battlefield: [opp_rhino, opp_gob], stack: [bolt_stk]})
      |> put_in([:players, "seat2", :life], 3)

    DecisionClient.answer_prompt(
      bolt_proj,
      %{
        kind: :choose_targets,
        message: "Choose target",
        options: %{
          legal_targets: [{:object, 1042}, {:object, 1047}, {:player, "seat2"}],
          min_targets: 1,
          max_targets: 1
        }
      },
      [],
      ctx
    )

    assert_received {:v8_payload, p_tgt}
    tgt_vals = Map.values(p_tgt["questions"]["target"]["criteria"])
    assert Enum.any?(tgt_vals, &(&1 =~ "Goblin Guide" and &1 =~ "KILLS IT!"))
    assert Enum.any?(tgt_vals, &(&1 =~ "Siege Rhino" and &1 =~ "does NOT kill"))
    assert Enum.any?(tgt_vals, &(&1 =~ "seat2" and &1 =~ "LETHAL — WINS THE GAME!"))

    # 4. Combat anti-vote-splitting overrides "Hold back all" at 0.42 vs 0.58 split attacks
    atk_split_http = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)

      probs =
        Map.new(crit, fn {k, d} ->
          cond do
            d =~ "Do not attack" -> {k, 0.42}
            d =~ "5 total power" -> {k, 0.28}
            d =~ "Mantis Rider" -> {k, 0.18}
            true -> {k, 0.12}
          end
        end)

      {hold_k, _} = Enum.find(crit, fn {_k, d} -> d =~ "Do not attack" end)

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 60},
          "answers" => %{qkey => %{"choice" => hold_k, "probabilities" => probs}}
        })}}
    end

    ctx_atk =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: atk_split_http,
        anti_vote_split?: true
      )

    {atk_ans, _tr, _} =
      DecisionClient.answer_prompt(
        base_proj(%{battlefield: [bear, flyer]}),
        %{
          kind: :declare_attackers,
          message: "Declare attackers",
          options: %{candidates: [1040, 1041], valid_targets: [{:player, "seat2"}]}
        },
        [],
        ctx_atk
      )

    assert map_size(atk_ans) == 2
  end

  test "Iteration 9: adaptive order-reversal debiasing cancels positional bias on close calls and detects combined lethal burn" do
    # 1. Order-reversal debiasing cancels recency bias when top1 - top2 < debias_margin
    test_pid = self()

    biased_http = fn _url, _headers, body ->
      payload = JSON.decode!(body)
      {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
      send(test_pid, {:debias_call, crit})

      # True preference: Counterspell (0.52) > Pass (0.48), but strong +0.08 recency bias on o001!
      probs =
        Map.new(crit, fn {k, desc} ->
          base = if desc =~ "Counterspell", do: 0.52, else: 0.48
          bias = if k == "o001", do: 0.08, else: -0.08
          {k, Float.round(base + bias, 4)}
        end)

      {best_k, _} = Enum.max_by(probs, &elem(&1, 1))

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 50},
          "answers" => %{qkey => %{"choice" => best_k, "probabilities" => probs}}
        })}}
    end

    counter =
      card(1050, "Counterspell",
        zone: :hand,
        types: [:instant],
        mana_cost: %{U: 2},
        abilities: [%{id: 1, text: "Counter target spell."}]
      )

    opp_sp = %{
      object_id: 1051,
      name: "Siege Rhino",
      controller_id: "seat2",
      kind: :spell,
      stack_info: %{kind: :spell},
      abilities: []
    }

    proj_bias =
      base_proj(%{stack: [opp_sp]})
      |> put_in([:players, "seat1", :hand], [counter])

    ctx_debias =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: biased_http,
        debias_margin: 0.20,
        seed: 42
      )

    {chosen, trace, _} =
      DecisionClient.choose_action(
        proj_bias,
        [:pass_priority, {:cast_spell, 1050, %{}}],
        [],
        ctx_debias
      )

    # Regardless of shuffle order, averaging forward + reversed cancels the +/-0.08 positional bias!
    assert chosen == {:cast_spell, 1050, %{}}
    assert_received {:debias_call, c1}
    assert_received {:debias_call, c2}
    assert c1["o000"] == c2["o001"]
    assert length(trace.prompt_requests) == 2

    # 2. Combined lethal burn in hand detected when Bolt (3) + Fireblast (4) >= 6 life
    mtn1 =
      card(1052, "Mountain",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Mountain"],
        abilities: [%{id: 1, text: "{T}: Add {R}."}]
      )

    bolt =
      card(1053, "Lightning Bolt",
        zone: :hand,
        types: [:instant],
        mana_cost: %{R: 1},
        abilities: [%{id: 1, text: "Lightning Bolt deals 3 damage to any target."}]
      )

    fireblast =
      card(1054, "Fireblast",
        zone: :hand,
        types: [:instant],
        mana_cost: %{R: 2, generic: 4},
        abilities: [%{id: 1, text: "Fireblast deals 4 damage to any target."}]
      )

    burn_proj =
      base_proj(%{battlefield: [mtn1, %{mtn1 | object_id: 1055}]})
      |> put_in([:players, "seat1", :hand], [bolt, fireblast])
      |> put_in([:players, "seat2", :life], 6)

    DecisionClient.choose_action(
      burn_proj,
      [
        :pass_priority,
        {:cast_spell, 1053, %{}},
        {:cast_spell, 1054, %{using: :alternative}}
      ],
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:burn_payload, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 50},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:burn_payload, bp}
    assert bp["questions"]["action"]["instructions"] =~ "COMBINED LETHAL BURN IN HAND"
  end

  test "iteration 10: mulligan_bottom protects scarce lands, attacker anti-vote-split respects CAUTION, summoning-sick self-pump pruned" do
    test_pid = self()

    # 1. Putrid Leech summoning-sick precombat self-pump is pruned on empty stack,
    #    kept when able to attack or when Bolt is on stack; Wild Mongrel discard pump preserved.
    leech_sick =
      card(1060, "Putrid Leech",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        summoning_sick?: true,
        abilities: [
          %{
            id: 1,
            text:
              "Pay 2 life: Putrid Leech gets +2/+2 until end of turn. Activate only once each turn."
          }
        ]
      )

    mongrel_sick =
      card(1061, "Wild Mongrel",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        summoning_sick?: true,
        abilities: [
          %{id: 1, text: "Discard a card: Wild Mongrel gets +1/+1 until end of turn."}
        ]
      )

    proj_sick = base_proj(%{battlefield: [leech_sick, mongrel_sick], phase: :precombat_main})

    pruned_sick =
      ActionDedup.prune_redundant_actions(
        [{:activate_ability, 1060, 1}, {:activate_ability, 1061, 1}, :pass_priority],
        proj_sick
      )

    refute {:activate_ability, 1060, 1} in pruned_sick
    assert {:activate_ability, 1061, 1} in pruned_sick

    # When Putrid Leech is NOT summoning sick, it can pump before attacking
    leech_ready = %{leech_sick | summoning_sick?: false}
    proj_ready = base_proj(%{battlefield: [leech_ready], phase: :precombat_main})

    assert {:activate_ability, 1060, 1} in ActionDedup.prune_redundant_actions(
             [{:activate_ability, 1060, 1}, :pass_priority],
             proj_ready
           )

    # When Lightning Bolt is on the stack, even summoning-sick Putrid Leech can pump to survive!
    bolt_stack =
      card(1062, "Lightning Bolt",
        controller_id: "seat2",
        zone: :stack,
        types: [:instant],
        stack_info: %{kind: :spell, rules_text: "Lightning Bolt deals 3 damage to any target."}
      )

    proj_bolt =
      base_proj(%{battlefield: [leech_sick], stack: [bolt_stack], phase: :precombat_main})

    assert {:activate_ability, 1060, 1} in ActionDedup.prune_redundant_actions(
             [{:activate_ability, 1060, 1}, :pass_priority],
             proj_bolt
           )

    # 2. mulligan_bottom tags scarce land with CRITICAL DO NOT bottom and high-MV card as good candidate
    sole_island =
      card(1070, "Island",
        zone: :hand,
        types: [:land],
        subtypes: [:Island],
        abilities: [%{id: 1, text: "{T}: Add {U}."}]
      )

    terror =
      card(1071, "Tolarian Terror",
        zone: :hand,
        types: [:creature],
        mana_cost: %{generic: 6, U: 1}
      )

    consider =
      card(1072, "Consider",
        zone: :hand,
        types: [:instant],
        mana_cost: %{U: 1}
      )

    mull_proj =
      base_proj(%{phase: :pregame, step: :pregame, turn_number: 0})
      |> put_in([:players, "seat1", :hand], [sole_island, terror, consider])

    DecisionClient.answer_prompt(
      mull_proj,
      %{
        kind: :mulligan_bottom,
        message: "Bottom 1",
        options: %{hand: [sole_island, terror, consider], count: 1}
      },
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:mull_bottom_payload, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 50},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:mull_bottom_payload, mp}
    mb_crit = mp["questions"]["mull_bottom"]["criteria"] |> Map.values()

    assert Enum.any?(
             mb_crit,
             &(&1 =~ "Island" and &1 =~ "CRITICAL: only 1 land in hand — DO NOT bottom!")
           )

    assert Enum.any?(
             mb_crit,
             &(&1 =~ "Tolarian Terror" and &1 =~ "high mana cost (MV 7) — good bottom candidate")
           )

    assert mp["questions"]["mull_bottom"]["instructions"] =~ "NEVER bottom a land"

    # 3. Attacker anti-vote-splitting must NOT override Hold back all into a [CAUTION:] suicide attack
    bbe =
      card(1080, "Bloodbraid Elf",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 2,
        keywords: [:haste]
      )

    thrinax =
      card(1081, "Sprouting Thrinax",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 3
      )

    baneslayer =
      card(1082, "Baneslayer Angel",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 5,
        toughness: 5,
        keywords: [:flying, :first_strike, :lifelink]
      )

    atk_proj =
      base_proj(%{
        battlefield: [bbe, thrinax, baneslayer],
        phase: :combat,
        step: :declare_attackers
      })

    {atk_choice, _trace, _} =
      DecisionClient.answer_prompt(
        atk_proj,
        %{
          kind: :declare_attackers,
          message: "Declare attackers",
          options: %{
            eligible_attackers: [1080, 1081],
            valid_defenders: [%{kind: :player, player_id: "seat2"}]
          }
        },
        [],
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "test",
          http_fun: fn _u, _h, body ->
            payload = JSON.decode!(body)
            {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
            hold_k = Enum.find_value(crit, fn {k, v} -> if v =~ "Hold back", do: k end)
            other_ks = crit |> Map.keys() |> Enum.reject(&(&1 == hold_k))
            # Hold back gets 0.39, 3 attack options split 0.25 / 0.22 / 0.14
            probs =
              other_ks
              |> Enum.with_index()
              |> Enum.into(%{hold_k => 0.39}, fn {k, idx} ->
                {k, Enum.at([0.25, 0.22, 0.14], idx, 0.0)}
              end)

            {:ok,
             {200, [],
              JSON.encode!(%{
                "usage" => %{"input_tokens" => 50},
                "answers" => %{qkey => %{"choice" => hold_k, "probabilities" => probs}}
              })}}
          end
        )
      )

    assert atk_choice == %{}
  end

  test "iteration 11: unaffordable kicker auto-declines, graveyard reanimation highlights biggest threat, daily-quota 429 fails fast" do
    test_pid = self()

    # 1. Unaffordable kicker auto-declines without calling the API (prevents cancelled casts)
    swamp1 =
      card(1090, "Swamp",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Swamp"],
        abilities: [%{id: 1, text: "{T}: Add {B}."}]
      )

    nullpriest_stack =
      card(1094, "Nullpriest of Oblivion",
        zone: :stack,
        types: [:creature],
        mana_cost: %{generic: 1, B: 1},
        abilities: [%{id: 1, text: "Kicker {3}{B}"}]
      )

    # Only 4 untapped swamps -> cannot pay {1}{B} + {3}{B} = 6 mana
    proj_poor =
      base_proj(%{
        battlefield: [
          swamp1,
          %{swamp1 | object_id: 1091},
          %{swamp1 | object_id: 1092},
          %{swamp1 | object_id: 1093}
        ],
        stack: [nullpriest_stack]
      })

    {kick_poor, _trace, ctx_poor} =
      DecisionClient.answer_prompt(
        proj_poor,
        %{kind: :choose_kicker, message: "Pay kicker?", options: %{kicker_cost_text: "{3}{B}"}},
        [],
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "test",
          http_fun: fn _u, _h, _b -> flunk("should not call API when kicker is unaffordable") end
        )
      )

    assert kick_poor == false
    assert ctx_poor.stats.api_calls == 0

    # With 6 untapped swamps -> affordable, calls API with mana hint
    proj_rich =
      %{
        proj_poor
        | battlefield:
            proj_poor.battlefield ++ [%{swamp1 | object_id: 1095}, %{swamp1 | object_id: 1096}]
      }

    {kick_rich, _trace, ctx_rich} =
      DecisionClient.answer_prompt(
        proj_rich,
        %{kind: :choose_kicker, message: "Pay kicker?", options: %{kicker_cost_text: "{3}{B}"}},
        [],
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "test",
          http_fun: fn _u, _h, body ->
            payload = JSON.decode!(body)
            send(test_pid, {:kicker_payload, payload})

            {:ok,
             {200, [],
              JSON.encode!(%{
                "usage" => %{"input_tokens" => 40},
                "answers" => %{"kicker" => %{"noul" => 0.8}}
              })}}
          end
        )
      )

    assert kick_rich == true
    assert ctx_rich.stats.api_calls == 1
    assert_received {:kicker_payload, kp}

    assert kp["questions"]["kicker"]["instructions"] =~
             "6 mana available; casting kicked costs 6 total mana"

    # 2. Graveyard reanimation targets highlight biggest threat and give reanimation instructions
    sire =
      card(1100, "Sire of Seven Deaths",
        zone: :graveyard,
        types: [:creature],
        mana_cost: %{generic: 7},
        power: 7,
        toughness: 7,
        keywords: [:first_strike, :vigilance, :menace, :trample, :lifelink, :reach]
      )

    small_priest =
      card(1101, "Nullpriest of Oblivion",
        zone: :graveyard,
        types: [:creature],
        mana_cost: %{generic: 1, B: 1},
        power: 2,
        toughness: 1,
        keywords: [:lifelink, :menace]
      )

    gy_proj =
      base_proj(%{battlefield: [swamp1]})
      |> put_in([:players, "seat1", :graveyard], [sire, small_priest])

    DecisionClient.answer_prompt(
      gy_proj,
      %{
        kind: :choose_targets,
        message: "Choose target for Nullpriest of Oblivion's trigger.",
        options: %{
          legal_targets: [{:object, 1100}, {:object, 1101}],
          min_targets: 1,
          max_targets: 1,
          description: "Choose target"
        }
      },
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:reanim_payload, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 50},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:reanim_payload, rp}
    assert rp["questions"]["target"]["instructions"] =~ "GRAVEYARD RETURN / REANIMATION"
    reanim_vals = rp["questions"]["target"]["criteria"] |> Map.values()

    assert Enum.any?(
             reanim_vals,
             &(&1 =~ "Sire of Seven Deaths" and &1 =~ "[STRONGEST REANIMATION TARGET]")
           )

    refute Enum.any?(
             reanim_vals,
             &(&1 =~ "Nullpriest of Oblivion" and &1 =~ "[STRONGEST REANIMATION TARGET]")
           )

    # 3. HTTP 429 with huge Retry-After (>60s daily quota) fails fast without sleeping or retrying
    t0 = System.monotonic_time(:millisecond)

    {_act, _trace, ctx_429} =
      DecisionClient.choose_action(
        base_proj(%{battlefield: [swamp1]}),
        [:pass_priority, {:play_land, 10}],
        [],
        DecisionClient.new_ctx(
          backend: :gemini,
          api_key: "test",
          http_fun: fn _u, _h, _b ->
            {:ok,
             {429, [{~c"retry-after", ~c"50758"}],
              ~s({"error":{"message":"Daily quota exceeded"}})}}
          end
        )
      )

    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed < 1_000
    assert ctx_429.stats.retries == 0
    assert ctx_429.stats.api_errors == 1
    assert ctx_429.stats.fallbacks == 1
  end

  test "iteration 12: shared-state multi-question modes (:debias, :factored, :score_only, :score_ensemble) run in a single HTTP call" do
    test_pid = self()

    mtn =
      card(1110, "Mountain",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Mountain"],
        abilities: [%{id: 1, text: "{T}: Add {R}."}]
      )

    bolt =
      card(1111, "Lightning Bolt",
        zone: :hand,
        types: [:instant],
        mana_cost: %{R: 1},
        abilities: [%{id: 1, text: "Lightning Bolt deals 3 damage to any target."}]
      )

    guide =
      card(1112, "Goblin Guide",
        zone: :hand,
        types: [:creature],
        mana_cost: %{R: 1},
        power: 2,
        toughness: 2,
        keywords: [:haste]
      )

    proj =
      base_proj(%{battlefield: [mtn]})
      |> put_in([:players, "seat1", :hand], [bolt, guide])

    legal = [:pass_priority, {:cast_spell, 1111, %{}}, {:cast_spell, 1112, %{}}]

    # 1. :debias sends q_fwd + q_rev in ONE call and cancels recency bias
    debias_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:shared_debias_qs, Map.keys(payload["questions"])})

      answers =
        Map.new(payload["questions"], fn {qk, %{"criteria" => crit}} ->
          # Strong +0.10 recency bias on o002, true utility: guide=0.50, pass=0.45, bolt=0.05
          probs =
            Map.new(crit, fn {k, v} ->
              base =
                cond do
                  v =~ "Goblin Guide" -> 0.50
                  v =~ "Pass" -> 0.45
                  true -> 0.05
                end

              bias = if k == "o002", do: 0.12, else: if(k == "o000", do: -0.12, else: 0.0)
              {k, max(0.01, base + bias)}
            end)

          {top, _} = Enum.max_by(probs, &elem(&1, 1))
          {qk, %{"choice" => top, "probabilities" => probs}}
        end)

      {:ok, {200, [], JSON.encode!(%{"usage" => %{"input_tokens" => 90}, "answers" => answers})}}
    end

    {ch_d, _tr, ctx_d} =
      DecisionClient.choose_action(
        proj,
        legal,
        [],
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "test",
          http_fun: debias_http,
          shared_choice_mode: :debias,
          seed: 7
        )
      )

    assert ch_d == {:cast_spell, 1112, %{}}
    assert ctx_d.stats.api_calls == 1
    assert_received {:shared_debias_qs, d_qs}
    assert Enum.sort(d_qs) == ["action", "action_rev"]

    # 2. :score_ensemble sends choice + rev + per-option scores in ONE call and lets strong score override weak choice
    ens_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:shared_ens_qs, Map.keys(payload["questions"])})

      answers =
        Map.new(payload["questions"], fn
          {qk, %{"type" => "choice", "criteria" => crit}} ->
            # Choice slightly favors Pass (0.40) vs Guide (0.35) vs Bolt (0.25)
            probs =
              Map.new(crit, fn {k, v} ->
                p =
                  cond do
                    v =~ "Pass" -> 0.40
                    v =~ "Goblin Guide" -> 0.35
                    true -> 0.25
                  end

                {k, p}
              end)

            {top, _} = Enum.max_by(probs, &elem(&1, 1))
            {qk, %{"choice" => top, "probabilities" => probs}}

          {qk, %{"type" => "score", "instructions" => inst}} ->
            sc =
              cond do
                inst =~ "Goblin Guide" -> 3.6
                inst =~ "Lightning Bolt" -> 1.8
                true -> 1.0
              end

            {qk, %{"score" => sc}}
        end)

      {:ok, {200, [], JSON.encode!(%{"usage" => %{"input_tokens" => 110}, "answers" => answers})}}
    end

    {ch_e, _tr, ctx_e} =
      DecisionClient.choose_action(
        proj,
        legal,
        [],
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "test",
          http_fun: ens_http,
          shared_choice_mode: :score_ensemble,
          seed: 7
        )
      )

    assert ch_e == {:cast_spell, 1112, %{}}
    assert ctx_e.stats.api_calls == 1
    assert_received {:shared_ens_qs, e_qs}
    assert length(e_qs) == 5

    # 3. :factored sends action + action_rev + action_act + action_active in ONE call
    fac_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:shared_fac_qs, Map.keys(payload["questions"])})

      answers =
        Map.new(payload["questions"], fn
          {qk, %{"type" => "noul"}} ->
            {qk, %{"noul" => 0.85}}

          {qk, %{"type" => "choice", "criteria" => crit}} ->
            probs =
              Map.new(crit, fn {k, v} ->
                p = if v =~ "Goblin Guide", do: 0.60, else: 0.20
                {k, p}
              end)

            {top, _} = Enum.max_by(probs, &elem(&1, 1))
            {qk, %{"choice" => top, "probabilities" => probs}}
        end)

      {:ok, {200, [], JSON.encode!(%{"usage" => %{"input_tokens" => 100}, "answers" => answers})}}
    end

    {ch_f, _tr, ctx_f} =
      DecisionClient.choose_action(
        proj,
        legal,
        [],
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "test",
          http_fun: fac_http,
          shared_choice_mode: :factored,
          seed: 7
        )
      )

    assert ch_f == {:cast_spell, 1112, %{}}
    assert ctx_f.stats.api_calls == 1
    assert_received {:shared_fac_qs, f_qs}
    assert Enum.sort(f_qs) == ["action", "action_act", "action_active", "action_rev"]
  end

  test "iteration 13: go-wide/trample guaranteed lethal, lifelink survival, sweeper math, Fireblast guard, draw timing, and threat priority tags" do
    test_pid = self()

    # 1. Go-wide guaranteed lethal even through an untapped blocker (4x 2/2 vs 1x 3/3 at 6 opp life)
    bears =
      for id <- 1120..1123 do
        card(id, "Grizzly Bears",
          zone: :battlefield,
          types: [:creature],
          power: 2,
          toughness: 2
        )
      end

    opp_blk =
      card(1124, "Centaur Courser",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 3
      )

    gw_proj =
      base_proj(%{battlefield: bears ++ [opp_blk], phase: :combat, step: :declare_attackers})
      |> put_in([:players, "seat2", :life], 6)

    {:joint, atk_items} =
      CoordinatedDecision.plan_attackers(
        gw_proj,
        [1120, 1121, 1122, 1123],
        [{:player, "seat2"}],
        fn _, _ -> "seat2 (6 life)" end,
        tactical_hints?: true
      )

    all_four = Enum.find(atk_items, fn {asgn, _, _} -> map_size(asgn) == 4 end)
    assert elem(all_four, 1) =~ "GUARANTEED LETHAL (6+ dmg even through blocks vs 6 life)"

    # With a 3/3 Lifelink blocker instead, 4x 2/2 is NOT guaranteed lethal at 6 life (stops 2 + gains 3 = net 3)
    ll_blk = %{opp_blk | keywords: [:lifelink]}
    ll_proj = %{gw_proj | battlefield: bears ++ [ll_blk]}

    {:joint, ll_items} =
      CoordinatedDecision.plan_attackers(
        ll_proj,
        [1120, 1121, 1122, 1123],
        [{:player, "seat2"}],
        fn _, _ -> "seat2 (6 life)" end,
        tactical_hints?: true
      )

    all_four_ll = Enum.find(ll_items, fn {asgn, _, _} -> map_size(asgn) == 4 end)
    refute elem(all_four_ll, 1) =~ "LETHAL"

    # 2. Lifelink blocker survival math in plan_blockers
    opp_giant =
      card(1125, "Hill Giant",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 3
      )

    opp_flyer =
      card(1126, "Wind Drake",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        keywords: [:flying]
      )

    my_ll =
      card(1127, "Ajani's Sunstriker",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        keywords: [:lifelink]
      )

    blk_proj =
      base_proj(%{
        battlefield: [opp_giant, opp_flyer, my_ll],
        phase: :combat,
        step: :declare_blockers,
        combat: %{
          attackers: [
            %{attacker_id: 1125, defending: %{kind: :player, player_id: "seat1"}},
            %{attacker_id: 1126, defending: %{kind: :player, player_id: "seat1"}}
          ]
        }
      })
      |> put_in([:players, "seat1", :life], 2)

    {:joint, blk_items} = CoordinatedDecision.plan_blockers(blk_proj, [1127], [1125, 1126])
    ll_block = Enum.find(blk_items, fn {asgn, _, _} -> map_size(asgn) == 1 end)
    assert elem(ll_block, 1) =~ "+2 lifelink"
    assert elem(ll_block, 1) =~ "survives at 2 life"

    # 3. Fireblast non-lethal alt-cost warning + Sweeper net value + Sorcery/Instant draw timing
    mtn1 =
      card(1130, "Mountain",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Mountain"],
        abilities: [%{id: 1, text: "{T}: Add {R}."}]
      )

    mtn2 = %{mtn1 | object_id: 1131}

    isl1 =
      card(1132, "Island",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Island"],
        abilities: [%{id: 1, text: "{T}: Add {U}."}]
      )

    isl2 = %{isl1 | object_id: 1133}

    fireblast =
      card(1134, "Fireblast",
        zone: :hand,
        types: [:instant],
        mana_cost: %{generic: 4, R: 2},
        abilities: [
          %{
            id: 1,
            text:
              "You may sacrifice two Mountains rather than pay this spell's mana cost. Fireblast deals 4 damage to any target."
          }
        ]
      )

    wrath =
      card(1135, "Day of Judgment",
        zone: :hand,
        types: [:sorcery],
        mana_cost: %{generic: 2, W: 2},
        abilities: [%{id: 1, text: "Destroy all creatures."}]
      )

    preordain =
      card(1136, "Preordain",
        zone: :hand,
        types: [:sorcery],
        mana_cost: %{U: 1},
        abilities: [%{id: 1, text: "Scry 2, then draw a card."}]
      )

    ingenuity =
      card(1137, "Jace's Ingenuity",
        zone: :hand,
        types: [:instant],
        mana_cost: %{generic: 3, U: 2},
        abilities: [%{id: 1, text: "Draw three cards."}]
      )

    prio_proj =
      base_proj(%{
        battlefield: [mtn1, mtn2, isl1, isl2, opp_giant, opp_flyer],
        phase: :precombat_main
      })
      |> put_in([:players, "seat1", :hand], [fireblast, wrath, preordain, ingenuity])
      |> put_in([:players, "seat2", :life], 19)

    DecisionClient.choose_action(
      prio_proj,
      [
        :pass_priority,
        {:cast_spell, 1134, %{using: :alternative}},
        {:cast_spell, 1135, %{}},
        {:cast_spell, 1136, %{}},
        {:cast_spell, 1137, %{}}
      ],
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:v13_prio, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 50},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:v13_prio, pp}
    vals = pp["questions"]["action"]["criteria"] |> Map.values()
    assert Enum.any?(vals, &(&1 =~ "Fireblast" and &1 =~ "WARNING: SACRIFICES YOUR LANDS"))

    assert Enum.any?(
             vals,
             &(&1 =~ "Day of Judgment" and
                 &1 =~ "SWEEPER: destroys 2 opp (5 pwr) vs 0 yours (0 pwr) — GREAT VALUE!")
           )

    assert Enum.any?(
             vals,
             &(&1 =~ "Preordain" and &1 =~ "sorcery-speed — cast on your main phase")
           )

    assert Enum.any?(
             vals,
             &(&1 =~ "Jace's Ingenuity" and
                 &1 =~ "instant-speed draw — usually better on opponent's end step")
           )

    # 4. Burn spell target tagging: Augur (1/3 vanilla) gets low-power warning, Archdruid gets ENGINE, Jace gets PLANESWALKER
    augur =
      card(1140, "Augur of Bolas",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 3
      )

    archdruid =
      card(1141, "Elvish Archdruid",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: 1,
            text:
              "Other Elf creatures you control get +1/+1. {T}: Add {G} for each Elf you control."
          }
        ]
      )

    jace =
      card(1142, "Jace, the Mind Sculptor",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:planeswalker]
      )

    bolt_stack =
      card(1143, "Lightning Bolt",
        zone: :stack,
        types: [:instant],
        abilities: [%{id: 1, text: "Lightning Bolt deals 3 damage to any target."}]
      )
      |> Map.put(:stack_info, %{
        kind: :spell,
        rules_text: "Lightning Bolt deals 3 damage to any target."
      })

    tgt_proj = base_proj(%{battlefield: [augur, archdruid, jace], stack: [bolt_stack]})

    DecisionClient.answer_prompt(
      tgt_proj,
      %{
        kind: :choose_targets,
        message: "Choose target",
        options: %{
          legal_targets: [{:object, 1140}, {:object, 1141}, {:object, 1142}, {:player, "seat2"}],
          min_targets: 1,
          max_targets: 1,
          description: "Choose target"
        }
      },
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:v13_tgt, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 50},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:v13_tgt, tp}
    tvals = tp["questions"]["target"]["criteria"] |> Map.values()
    assert Enum.any?(tvals, &(&1 =~ "Augur of Bolas" and &1 =~ "low-power blocker"))

    assert Enum.any?(
             tvals,
             &(&1 =~ "Elvish Archdruid" and &1 =~ "[KILLS IT!]" and &1 =~ "[HIGH-VALUE ENGINE]")
           )

    assert Enum.any?(
             tvals,
             &(&1 =~ "Jace, the Mind Sculptor" and &1 =~ "[HIGH-PRIORITY PLANESWALKER]")
           )
  end

  test "iteration 14: ETB wall not tagged engine, dominated over-blocks pruned, self-wipe SmartPass response preserved, Raid/Chart postcombat deferral, Flash & Firebrand timing" do
    test_pid = self()

    # 1. Dominated multi-block pruned: 2x 1/1 Goblin Token blocking 2/1 Savannah Lions loses 2 vs 1 -> PRUNED!
    lions =
      card(1150, "Savannah Lions",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 1
      )

    gob1 =
      card(1151, "Goblin Token", zone: :battlefield, types: [:creature], power: 1, toughness: 1)

    gob2 =
      card(1152, "Goblin Token", zone: :battlefield, types: [:creature], power: 1, toughness: 1)

    blk_proj =
      base_proj(%{
        battlefield: [lions, gob1, gob2],
        phase: :combat,
        step: :declare_blockers,
        combat: %{
          attackers: [%{attacker_id: 1150, defending: %{kind: :player, player_id: "seat1"}}]
        }
      })

    {:joint, blk_items} = CoordinatedDecision.plan_blockers(blk_proj, [1151, 1152], [1150])
    refute Enum.any?(blk_items, fn {asgn, _, _} -> map_size(asgn) == 2 end)
    assert Enum.any?(blk_items, fn {asgn, _, _} -> map_size(asgn) == 1 end)

    # 2. SmartPass does NOT auto-yield on your own Nevinyrral's Disk when Rainbow Efreet can phase out!
    efreet =
      card(1153, "Rainbow Efreet",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 1,
        abilities: [%{id: 1, text: "{U}{U}: Rainbow Efreet phases out."}]
      )

    disk_stack =
      card(1154, "Nevinyrral's Disk",
        zone: :stack,
        types: [:artifact],
        abilities: [%{id: 1, text: "Destroy all artifacts, creatures, and enchantments."}]
      )
      |> Map.put(:stack_info, %{
        kind: :activated,
        rules_text: "Destroy all artifacts, creatures, and enchantments."
      })

    wipe_proj = base_proj(%{battlefield: [efreet], stack: [disk_stack]})

    refute SmartPass.auto_pass?(
             wipe_proj,
             "seat1",
             [:pass_priority, {:activate_ability, 1153, 1}],
             true
           )

    # 3. Wall of Omens (one-shot ETB draw) is NOT tagged [HIGH-VALUE ENGINE]
    wall =
      card(1155, "Wall of Omens",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 0,
        toughness: 4,
        keywords: [:defender],
        abilities: [%{id: 1, text: "When Wall of Omens enters, draw a card."}]
      )

    bolt_stack =
      card(1156, "Lightning Bolt",
        zone: :stack,
        types: [:instant],
        abilities: [%{id: 1, text: "Lightning Bolt deals 3 damage to any target."}]
      )
      |> Map.put(:stack_info, %{
        kind: :spell,
        rules_text: "Lightning Bolt deals 3 damage to any target."
      })

    wall_proj = base_proj(%{battlefield: [wall], stack: [bolt_stack]})

    DecisionClient.answer_prompt(
      wall_proj,
      %{
        kind: :choose_targets,
        message: "Choose target",
        options: %{
          legal_targets: [{:object, 1155}, {:player, "seat2"}],
          min_targets: 1,
          max_targets: 1,
          description: "Choose target"
        }
      },
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:v14_wall, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 40},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:v14_wall, wp}
    wvals = wp["questions"]["target"]["criteria"] |> Map.values()
    refute Enum.any?(wvals, &(&1 =~ "Wall of Omens" and &1 =~ "HIGH-VALUE ENGINE"))

    # 4. Precombat Chart a Course deferral + Flash creature + Firebrand sac-ping warning + Disk cast NOT tagged sweeper
    firebrand =
      card(1160, "Fanatical Firebrand",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 1,
        keywords: [:haste],
        abilities: [
          %{id: 1, text: "{T}, Sacrifice Fanatical Firebrand: It deals 1 damage to any target."}
        ]
      )

    chart =
      card(1161, "Chart a Course",
        zone: :hand,
        types: [:sorcery],
        mana_cost: %{generic: 1, U: 1},
        abilities: [
          %{id: 1, text: "Draw two cards. Then discard a card unless you attacked this turn."}
        ]
      )

    cutthroat =
      card(1162, "Brineborn Cutthroat",
        zone: :hand,
        types: [:creature],
        mana_cost: %{generic: 1, U: 1},
        power: 2,
        toughness: 1,
        keywords: [:flash]
      )

    disk_hand =
      card(1163, "Nevinyrral's Disk",
        zone: :hand,
        types: [:artifact],
        mana_cost: %{generic: 4},
        abilities: [
          %{id: 1, text: "{1}, {T}: Destroy all artifacts, creatures, and enchantments."}
        ]
      )

    counter_hand =
      card(1164, "Negate", zone: :hand, types: [:instant], mana_cost: %{generic: 1, U: 1})

    prio_proj =
      base_proj(%{battlefield: [firebrand, wall], phase: :precombat_main})
      |> put_in([:players, "seat1", :hand], [chart, cutthroat, disk_hand, counter_hand])

    DecisionClient.choose_action(
      prio_proj,
      [
        :pass_priority,
        {:cast_spell, 1161, %{}},
        {:cast_spell, 1162, %{}},
        {:cast_spell, 1163, %{}},
        {:activate_ability, 1160, 1}
      ],
      [],
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test",
        http_fun: fn _u, _h, body ->
          payload = JSON.decode!(body)
          send(test_pid, {:v14_prio, payload})
          {qkey, %{"criteria" => crit}} = Enum.at(payload["questions"], 0)
          first = crit |> Map.keys() |> Enum.sort() |> hd()

          {:ok,
           {200, [],
            JSON.encode!(%{
              "usage" => %{"input_tokens" => 50},
              "answers" => %{
                qkey => %{"choice" => first, "probabilities" => one_hot(crit, first)}
              }
            })}}
        end
      )
    )

    assert_received {:v14_prio, pp}
    pvals = pp["questions"]["action"]["criteria"] |> Map.values()
    assert Enum.any?(pvals, &(&1 =~ "Chart a Course" and &1 =~ "CAUTION: DO NOT CAST PRECOMBAT"))

    assert Enum.any?(
             pvals,
             &(&1 =~ "Brineborn Cutthroat" and &1 =~ "FLASH — can cast on opponent's turn")
           )

    assert Enum.any?(pvals, &(&1 =~ "Fanatical Firebrand" and &1 =~ "sacrifices attacker"))
    refute Enum.any?(pvals, &(&1 =~ "Nevinyrral's Disk" and &1 =~ "SWEEPER:"))
  end

  test "iteration 15: public summoning sickness, buyback/opt-cost, Ravager guard, Scry/discard/modes, stack dmg, self-mill, Flash/Prowess" do
    test_pid = self()

    mock_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:v15_req, payload})
      {qkey, qspec} = Enum.at(payload["questions"], 0)

      ans =
        case qspec["type"] do
          "choice" ->
            first = qspec["criteria"] |> Map.keys() |> Enum.sort() |> hd()
            %{"choice" => first, "probabilities" => one_hot(qspec["criteria"], first)}

          "noul" ->
            %{"noul" => 0.8}
        end

      {:ok,
       {200, [], JSON.encode!(%{"usage" => %{"input_tokens" => 50}, "answers" => %{qkey => ans}})}}
    end

    ctx0 = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: mock_http)

    # 1. Public summoning sickness tracking: Putrid Leech cast on T3 has its Pay 2 life
    #    self-pump pruned even though proj omits :summoning_sick?, then unlocks on T5.
    leech =
      card(1201, "Putrid Leech",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{id: {:line, 1}, text: "Pay 2 life: Putrid Leech gets +2/+2 until end of turn."}
        ]
      )

    p_t1 =
      base_proj(%{
        turn_number: 1,
        battlefield: [],
        stack: [],
        exile: [],
        players: %{
          "seat1" => %{
            id: "seat1",
            name: "Jev",
            life: 20,
            counters: %{},
            mana_pool: %{},
            emblems: [],
            hand: [],
            library: %{count: 53, top: nil},
            graveyard: []
          },
          "seat2" => %{
            id: "seat2",
            name: "Jev",
            life: 20,
            counters: %{},
            mana_pool: %{},
            emblems: [],
            hand: %{count: 7},
            library: %{count: 53, top: nil},
            graveyard: []
          }
        }
      })

    {_a0, _, ctx1} = DecisionClient.choose_action(p_t1, [:pass_priority], [], ctx0)

    # T3 call 1 (before Leech resolves)
    p_t3_a = %{p_t1 | turn_number: 3}
    {_a1, _, ctx2} = DecisionClient.choose_action(p_t3_a, [:pass_priority], [], ctx1)

    # T3 call 2 (Leech just entered on T3 -> marked summoning_sick? -> self-pump pruned!)
    p_t3_b = %{p_t3_a | battlefield: [leech]}

    {act_t3, _, ctx3} =
      DecisionClient.choose_action(
        p_t3_b,
        [:pass_priority, {:activate_ability, 1201, {:line, 1}}],
        [],
        ctx2
      )

    assert act_t3 == :pass_priority
    refute_received {:v15_req, _}

    # T5 (seat1's next turn -> Leech is no longer summoning sick -> self-pump allowed!)
    p_t5 = %{p_t3_b | turn_number: 5}

    {_act_t5, _, ctx4} =
      DecisionClient.choose_action(
        p_t5,
        [:pass_priority, {:activate_ability, 1201, {:line, 1}}],
        [],
        ctx3
      )

    assert_received {:v15_req, _}

    # 2. Strictly-upside confirm_may auto-accepts with 0 API calls (Nettle Sentinel / Renewed Faith / Disciple)
    {may1, nil, _} =
      DecisionClient.answer_prompt(
        p_t5,
        %{
          kind: :confirm_may,
          message:
            "Nettle Sentinel: Whenever you cast a green spell, you may untap Nettle Sentinel.",
          options: %{}
        },
        [],
        ctx4
      )

    assert may1 == true
    refute_received {:v15_req, _}

    {may2, nil, _} =
      DecisionClient.answer_prompt(
        p_t5,
        %{
          kind: :confirm_may,
          message:
            "Disciple of the Vault: Whenever an artifact is put into a graveyard, you may have target opponent lose 1 life.",
          options: %{}
        },
        [],
        ctx4
      )

    assert may2 == true
    refute_received {:v15_req, _}

    # 3. Unaffordable choose_buyback auto-declines (Capsize {1}{U}{U} + buyback {3} with 4 mana; Forbid with 1 card)
    islands_4 =
      for i <- 1..4 do
        card(1210 + i, "Island",
          controller_id: "seat1",
          zone: :battlefield,
          types: [:land],
          subtypes: ["Island"],
          abilities: [%{id: 1, text: "{T}: Add {U}."}]
        )
      end

    capsize =
      card(1220, "Capsize",
        controller_id: "seat1",
        zone: :stack,
        types: [:instant],
        mana_cost: %{generic: 1, U: 2}
      )

    p_bb_short = %{p_t5 | battlefield: islands_4, stack: [capsize]}

    {bb_short, nil, _} =
      DecisionClient.answer_prompt(
        p_bb_short,
        %{kind: :choose_buyback, message: "Capsize", options: %{buyback_cost_text: "{3}"}},
        [],
        ctx4
      )

    assert bb_short == false
    refute_received {:v15_req, _}

    forbid =
      card(1221, "Forbid",
        controller_id: "seat1",
        zone: :stack,
        types: [:instant],
        mana_cost: %{generic: 1, U: 2}
      )

    p_forbid_short = %{
      p_t5
      | stack: [forbid],
        players:
          put_in(p_t5.players, ["seat1", :hand], [
            card(1222, "Island", zone: :hand, types: [:land])
          ])
    }

    {bb_forbid, nil, _} =
      DecisionClient.answer_prompt(
        p_forbid_short,
        %{
          kind: :choose_buyback,
          message: "Forbid",
          options: %{buyback_cost_text: "Discard two cards"}
        },
        [],
        ctx4
      )

    assert bb_forbid == false
    refute_received {:v15_req, _}

    # 4. pay_optional_cost: Power Sink stack context + unaffordable auto-decline
    tithe = card(1225, "Tithe", controller_id: "seat1", zone: :stack, types: [:instant])

    power_sink =
      card(1226, "Power Sink",
        controller_id: "seat2",
        zone: :stack,
        types: [:instant]
      )
      |> Map.put(:stack_info, %{
        kind: :spell,
        targets: [{:object, 1225}],
        rules_text:
          "Counter target spell unless its controller pays {X}. If that player doesn't, they tap all lands with mana abilities they control and lose all unspent mana."
      })

    p_ps = %{p_t5 | battlefield: Enum.take(islands_4, 2), stack: [power_sink, tithe]}

    {pay_ps, _, _} =
      DecisionClient.answer_prompt(
        p_ps,
        %{
          kind: :pay_optional_cost,
          message: "Choose optional cost",
          options: %{cost_text: "{2}"}
        },
        [],
        ctx4
      )

    assert pay_ps == true
    assert_received {:v15_req, ps_req}
    assert ps_req["questions"]["pay_opt"]["instructions"] =~ "Power Sink is countering your Tithe"
    assert ps_req["questions"]["pay_opt"]["instructions"] =~ "all your lands tap anyway"

    # Unaffordable {3} with 2 mana -> auto-declines
    {pay_short, nil, _} =
      DecisionClient.answer_prompt(
        p_ps,
        %{
          kind: :pay_optional_cost,
          message: "Choose optional cost",
          options: %{cost_text: "{3}"}
        },
        [],
        ctx4
      )

    assert pay_short == false
    refute_received {:v15_req, _}

    # 5. Arcbound Ravager sac-pump guard (only lands left on empty stack) + pay_cost_objects tags
    ravager =
      card(1230, "Arcbound Ravager",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:artifact, :creature],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            text: "Sacrifice an artifact: Put a +1/+1 counter on Arcbound Ravager."
          }
        ]
      )

    vault =
      card(1231, "Vault of Whispers",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:artifact, :land],
        abilities: [%{id: 1, text: "{T}: Add {B}."}]
      )

    p_rav = %{p_t5 | battlefield: [ravager, vault], stack: []}

    DecisionClient.choose_action(
      p_rav,
      [:pass_priority, {:activate_ability, 1230, {:line, 1}}],
      [],
      ctx4
    )

    assert_received {:v15_req, rav_req}
    rav_vals = rav_req["questions"]["action"]["criteria"] |> Map.values()

    assert Enum.any?(
             rav_vals,
             &(&1 =~ "Arcbound Ravager" and &1 =~ "ONLY LANDS LEFT TO SACRIFICE")
           )

    # pay_cost_objects tags Vault as CRITICAL: YOUR LAND and Ravager as SELF-SACRIFICE
    DecisionClient.answer_prompt(
      p_rav,
      %{
        kind: :pay_cost_objects,
        message: "Choose 1 object(s) to sacrifice for Arcbound Ravager's ability.",
        options: %{candidates: [ravager, vault], count: 1}
      },
      [],
      ctx4
    )

    assert_received {:v15_req, sac_req}
    sac_vals = sac_req["questions"]["sac_obj"]["criteria"] |> Map.values()
    assert Enum.any?(sac_vals, &(&1 =~ "Vault of Whispers" and &1 =~ "CRITICAL: YOUR LAND"))
    assert Enum.any?(sac_vals, &(&1 =~ "Arcbound Ravager" and &1 =~ "SELF-SACRIFICE"))

    # 6. Scry 1 uses explicit 2-way choice with playable-spell tag, cleanup_discard tags EXCESS LAND
    downfall =
      card(1240, "Hero's Downfall",
        controller_id: "seat1",
        zone: :library,
        types: [:instant],
        mana_cost: %{generic: 1, B: 2},
        abilities: [%{id: 1, text: "Destroy target creature or planeswalker."}]
      )

    DecisionClient.answer_prompt(
      p_bb_short,
      %{kind: :scry, message: "Scry 1", options: %{cards: [downfall]}},
      [],
      ctx4
    )

    assert_received {:v15_req, scry_req}
    assert scry_req["questions"]["scry"]["type"] == "choice"
    scry_vals = scry_req["questions"]["scry"]["criteria"] |> Map.values()
    assert Enum.any?(scry_vals, &(&1 =~ "Keep on TOP (draw it next)" and &1 =~ "playable spell"))

    plains_h = card(1241, "Plains", controller_id: "seat1", zone: :hand, types: [:land])
    wrath_h = card(1242, "Wrath of God", controller_id: "seat1", zone: :hand, types: [:sorcery])

    islands_6 =
      for i <- 1..6 do
        card(1242 + i, "Island", controller_id: "seat1", zone: :battlefield, types: [:land])
      end

    p_disc = %{p_t5 | battlefield: islands_6}

    DecisionClient.answer_prompt(
      p_disc,
      %{
        kind: :cleanup_discard,
        message: "Discard 1",
        options: %{hand: [plains_h, wrath_h], count: 1}
      },
      [],
      ctx4
    )

    assert_received {:v15_req, disc_req}
    disc_vals = disc_req["questions"]["discard"]["criteria"] |> Map.values()
    assert Enum.any?(disc_vals, &(&1 =~ "Plains" and &1 =~ "EXCESS LAND"))

    # 7. choose_modes (Umezawa's Jitte postcombat): tags -1/-1 KILLS opp & +2/+2 postcombat CAUTION
    lions =
      card(1250, "Savannah Lions",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 1
      )

    p_modes = %{p_t5 | phase: :postcombat_main, battlefield: [lions]}

    DecisionClient.answer_prompt(
      p_modes,
      %{
        kind: :choose_modes,
        message: "Choose mode",
        options: %{
          legal_modes: [1, 2, 3],
          modes: [
            %{id: 1, text: "Equipped creature gets +2/+2 until end of turn."},
            %{id: 2, text: "Target creature gets -1/-1 until end of turn."},
            %{id: 3, text: "You gain 2 life."}
          ]
        }
      },
      [],
      ctx4
    )

    assert_received {:v15_req, mode_req}
    mode_vals = mode_req["questions"]["mode"]["criteria"] |> Map.values()

    assert Enum.any?(
             mode_vals,
             &(&1 =~ "-1/-1" and &1 =~ "KILLS opp creature(s): Savannah Lions")
           )

    assert Enum.any?(mode_vals, &(&1 =~ "+2/+2" and &1 =~ "CAUTION: postcombat"))

    # 8. Target math: pending stack damage (Bituminous Blast + Bolt kills Baneslayer Angel)
    #    & Thought Scour self-mill synergy tags YOU!
    bsa =
      card(1260, "Baneslayer Angel",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 5,
        toughness: 5
      )

    bit_blast =
      card(1261, "Bituminous Blast", controller_id: "seat1", zone: :stack, types: [:instant])
      |> Map.put(:stack_info, %{
        kind: :spell,
        targets: [{:object, 1260}],
        rules_text: "Bituminous Blast deals 4 damage to target creature."
      })

    bolt =
      card(1262, "Lightning Bolt", controller_id: "seat1", zone: :stack, types: [:instant])
      |> Map.put(:stack_info, %{
        kind: :spell,
        targets: [],
        rules_text: "Lightning Bolt deals 3 damage to any target."
      })

    p_combo = %{p_t5 | battlefield: [bsa], stack: [bolt, bit_blast]}

    DecisionClient.answer_prompt(
      p_combo,
      %{
        kind: :choose_targets,
        message: "Choose target",
        options: %{
          legal_targets: [{:object, 1260}, {:player, "seat2"}],
          min_targets: 1,
          max_targets: 1
        }
      },
      [],
      ctx4
    )

    assert_received {:v15_req, combo_req}
    combo_vals = combo_req["questions"]["target"]["criteria"] |> Map.values()

    assert Enum.any?(
             combo_vals,
             &(&1 =~ "Baneslayer Angel" and &1 =~ "combined with pending stack damage")
           )

    scour =
      card(1265, "Thought Scour", controller_id: "seat1", zone: :stack, types: [:instant])
      |> Map.put(:stack_info, %{
        kind: :spell,
        targets: [],
        rules_text: "Target player mills two cards. Draw a card."
      })

    terror_h =
      card(1266, "Tolarian Terror",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        abilities: [
          %{
            id: 1,
            text:
              "This spell costs {1} less to cast for each instant and sorcery card in your graveyard."
          }
        ]
      )

    p_mill = %{
      p_t5
      | stack: [scour],
        players: put_in(p_t5.players, ["seat1", :hand], [terror_h])
    }

    DecisionClient.answer_prompt(
      p_mill,
      %{
        kind: :choose_targets,
        message: "Choose target player",
        options: %{
          legal_targets: [{:player, "seat1"}, {:player, "seat2"}],
          min_targets: 1,
          max_targets: 1
        }
      },
      [],
      ctx4
    )

    assert_received {:v15_req, mill_req}
    mill_vals = mill_req["questions"]["target"]["criteria"] |> Map.values()

    assert Enum.any?(
             mill_vals,
             &(&1 =~ "(YOU" and &1 =~ "TARGET YOURSELF — fuels your graveyard synergy")
           )

    assert mill_req["questions"]["target"]["instructions"] =~ "SELF-MILL GRAVEYARD SYNERGY"

    # 9. Flash blocker urgency + Prowess creature-before-noncreature sequencing
    cutthroat_h =
      card(1270, "Brineborn Cutthroat",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        keywords: [:flash],
        power: 2,
        toughness: 1
      )

    opp_atk =
      card(1271, "Siege Rhino",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 4,
        toughness: 5
      )

    p_flash = %{
      p_t5
      | active_player_id: "seat2",
        phase: :combat,
        step: :declare_attackers,
        battlefield: [opp_atk],
        combat: %{attackers: [%{attacker_id: 1271}]},
        players:
          p_t5.players
          |> put_in(["seat1", :life], 4)
          |> put_in(["seat1", :hand], [cutthroat_h])
    }

    DecisionClient.choose_action(
      p_flash,
      [:pass_priority, {:cast_spell, 1270, %{using: :normal}}],
      [],
      ctx4
    )

    assert_received {:v15_req, fl_req}
    fl_vals = fl_req["questions"]["action"]["criteria"] |> Map.values()

    assert Enum.any?(
             fl_vals,
             &(&1 =~ "Brineborn Cutthroat" and
                 &1 =~ "LETHAL INCOMING — FLASH BLOCKER SAVES YOUR LIFE")
           )

    swiftspear =
      card(1275, "Monastery Swiftspear",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        keywords: [:haste, :prowess],
        power: 1,
        toughness: 2
      )

    boltwave =
      card(1276, "Boltwave",
        controller_id: "seat1",
        zone: :hand,
        types: [:sorcery]
      )

    p_prow = %{
      p_t5
      | active_player_id: "seat1",
        phase: :precombat_main,
        players: put_in(p_t5.players, ["seat1", :hand], [swiftspear, boltwave])
    }

    DecisionClient.choose_action(
      p_prow,
      [
        :pass_priority,
        {:cast_spell, 1275, %{using: :normal}},
        {:cast_spell, 1276, %{using: :normal}}
      ],
      [],
      ctx4
    )

    assert_received {:v15_req, pr_req}
    pr_vals = pr_req["questions"]["action"]["criteria"] |> Map.values()

    assert Enum.any?(
             pr_vals,
             &(&1 =~ "Monastery Swiftspear" and &1 =~ "cast BEFORE noncreature spells")
           )
  end

  test "iteration 16: hard counters, tapland/shockland curve, cycling guard, sac -1/-1, Blinkmoth/Claws Out pruning, redundant multi-blocks" do
    test_pid = self()

    mock_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:v16_req, payload})
      {qkey, qspec} = Enum.at(payload["questions"], 0)

      ans =
        case qspec["type"] do
          "choice" ->
            first = qspec["criteria"] |> Map.keys() |> Enum.sort() |> hd()
            %{"choice" => first, "probabilities" => one_hot(qspec["criteria"], first)}

          "noul" ->
            %{"noul" => 0.8}
        end

      {:ok,
       {200, [], JSON.encode!(%{"usage" => %{"input_tokens" => 50}, "answers" => %{qkey => ans}})}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: mock_http)

    # 1. Hard counterspell (Counterspell) & Power Sink stack tags
    islands_3 =
      for i <- 1..3 do
        card(1300 + i, "Island",
          controller_id: "seat1",
          zone: :battlefield,
          types: [:land],
          subtypes: ["Island"],
          abilities: [%{id: 1, text: "{T}: Add {U}."}]
        )
      end

    opp_plains =
      card(1305, "Plains",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Plains"],
        tapped?: false,
        abilities: [%{id: 1, text: "{T}: Add {W}."}]
      )

    cs =
      card(1306, "Counterspell",
        controller_id: "seat1",
        zone: :hand,
        types: [:instant],
        mana_cost: %{U: 2},
        abilities: [%{id: 1, text: "Counter target spell."}]
      )

    psink =
      card(1307, "Power Sink",
        controller_id: "seat1",
        zone: :hand,
        types: [:instant],
        mana_cost: %{X: 1, U: 1},
        abilities: [%{id: 1, text: "Counter target spell unless its controller pays {X}."}]
      )

    champ =
      card(1308, "Soltari Champion",
        controller_id: "seat2",
        zone: :stack,
        types: [:creature]
      )
      |> Map.put(:stack_info, %{kind: :spell})

    p_cnt =
      base_proj(%{
        active_player_id: "seat2",
        battlefield: islands_3 ++ [opp_plains],
        stack: [champ],
        players: put_in(base_proj().players, ["seat1", :hand], [cs, psink])
      })

    DecisionClient.choose_action(
      p_cnt,
      [
        :pass_priority,
        {:cast_spell, 1306, %{using: :normal}},
        {:cast_spell, 1307, %{using: :normal}}
      ],
      [],
      ctx
    )

    assert_received {:v16_req, cnt_req}
    cnt_vals = cnt_req["questions"]["action"]["criteria"] |> Map.values()

    assert Enum.any?(
             cnt_vals,
             &(&1 =~ "Counterspell" and &1 =~ "HARD COUNTER — stops opp's Soltari Champion")
           )

    assert Enum.any?(
             cnt_vals,
             &(&1 =~ "Power Sink" and &1 =~ "HARD COUNTER — with X=2 opp cannot pay")
           )

    # 2. Tapland & shockland curve sequencing when no 1-drop in hand (checkland untouched!)
    plains_h =
      card(1310, "Plains",
        controller_id: "seat1",
        zone: :hand,
        types: [:land],
        abilities: [%{id: 1, text: "{T}: Add {W}."}]
      )

    temple_h =
      card(1311, "Temple of Triumph",
        controller_id: "seat1",
        zone: :hand,
        types: [:land],
        abilities: [%{id: 1, text: "Temple of Triumph enters tapped."}]
      )

    shrine_h =
      card(1312, "Godless Shrine",
        controller_id: "seat1",
        zone: :hand,
        types: [:land],
        abilities: [
          %{
            id: 1,
            text: "As Godless Shrine enters, you may pay 2 life. If you don't, it enters tapped."
          }
        ]
      )

    check_h =
      card(1313, "Glacial Fortress",
        controller_id: "seat1",
        zone: :hand,
        types: [:land],
        abilities: [
          %{
            id: 1,
            text: "Glacial Fortress enters tapped unless you control a Plains or an Island."
          }
        ]
      )

    two_drop =
      card(1314, "Dark Confidant",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        mana_cost: %{generic: 1, B: 1}
      )

    p_land =
      base_proj(%{
        turn_number: 1,
        battlefield: [],
        stack: [],
        players:
          put_in(base_proj().players, ["seat1", :hand], [
            plains_h,
            temple_h,
            shrine_h,
            check_h,
            two_drop
          ])
      })

    DecisionClient.choose_action(
      p_land,
      [
        :pass_priority,
        {:play_land, 1310},
        {:play_land, 1311},
        {:play_land, 1312},
        {:play_land, 1313}
      ],
      [],
      ctx
    )

    assert_received {:v16_req, land_req}
    land_vals = land_req["questions"]["action"]["criteria"] |> Map.values()
    assert Enum.any?(land_vals, &(&1 =~ "Temple of Triumph" and &1 =~ "GOOD TAPLAND TURN"))
    assert Enum.any?(land_vals, &(&1 =~ "Godless Shrine" and &1 =~ "GOOD SHOCKLAND-TAPPED TURN"))
    refute Enum.any?(land_vals, &(&1 =~ "Glacial Fortress" and &1 =~ "GOOD TAPLAND"))

    # 3. Shockland Pay 2 life curve awareness: no 1-drop -> advises DECLINE; 1-drop present -> advises PAY
    DecisionClient.answer_prompt(
      p_land,
      %{
        kind: :pay_optional_cost,
        message: "Pay 2 life for Godless Shrine?",
        options: %{cost_text: "Pay 2 life"}
      },
      [],
      ctx
    )

    assert_received {:v16_req, sh_no_req}
    assert sh_no_req["questions"]["pay_opt"]["type"] == "choice"
    sh_no_vals = sh_no_req["questions"]["pay_opt"]["criteria"] |> Map.values()
    assert Enum.any?(sh_no_vals, &(&1 =~ "SAVE 2 LIFE" and &1 =~ "RECOMMENDED"))

    one_drop =
      card(1315, "Kird Ape",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        mana_cost: %{R: 1}
      )

    p_land_1d = %{p_land | players: put_in(p_land.players, ["seat1", :hand], [one_drop])}

    DecisionClient.answer_prompt(
      p_land_1d,
      %{
        kind: :pay_optional_cost,
        message: "Pay 2 life for Stomping Ground?",
        options: %{cost_text: "Pay 2 life"}
      },
      [],
      ctx
    )

    assert_received {:v16_req, sh_yes_req}
    sh_yes_vals = sh_yes_req["questions"]["pay_opt"]["criteria"] |> Map.values()
    assert Enum.any?(sh_yes_vals, &(&1 =~ "cast Kird Ape on curve right now"))

    # 4. Cycling wipe caution + Plagued Rusalka non-kill caution
    vengeance =
      card(1320, "Akroma's Vengeance",
        controller_id: "seat1",
        zone: :hand,
        types: [:sorcery],
        abilities: [
          %{id: 1, text: "Destroy all artifacts, creatures, and enchantments."},
          %{id: {:line, 2}, text: "Cycling {3}"}
        ]
      )

    rusalka =
      card(1321, "Plagued Rusalka",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            text: "{B}, Sacrifice a creature: Target creature gets -1/-1 until end of turn."
          }
        ]
      )

    isamaru =
      card(1322, "Isamaru, Hound of Konda",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2
      )

    watchwolf =
      card(1323, "Watchwolf",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 3
      )

    p_cyc =
      base_proj(%{
        battlefield: [rusalka, isamaru, watchwolf],
        stack: [],
        players: put_in(base_proj().players, ["seat1", :hand], [vengeance])
      })

    DecisionClient.choose_action(
      p_cyc,
      [
        :pass_priority,
        {:activate_ability, 1320, {:line, 2}},
        {:activate_ability, 1321, {:line, 1}}
      ],
      [],
      ctx
    )

    assert_received {:v16_req, cyc_req}
    cyc_vals = cyc_req["questions"]["action"]["criteria"] |> Map.values()

    assert Enum.any?(
             cyc_vals,
             &(&1 =~ "Akroma's Vengeance" and &1 =~ "cycles away your board wipe")
           )

    assert Enum.any?(
             cyc_vals,
             &(&1 =~ "Plagued Rusalka" and &1 =~ "CANNOT kill any opponent creature")
           )

    # 5. ActionDedup prunes Blinkmoth Nexus solo {T} self-pump & empty-board Claws Out
    blink =
      card(1330, "Blinkmoth Nexus",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:land, :artifact, :creature],
        subtypes: ["Blinkmoth"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 2},
            text: "{1}, {T}: Target Blinkmoth creature gets +1/+1 until end of turn."
          }
        ]
      )

    claws =
      card(1331, "Claws Out",
        controller_id: "seat1",
        zone: :hand,
        types: [:instant],
        abilities: [%{id: 1, text: "Creatures you control get +2/+2 until end of turn."}]
      )

    p_blink = base_proj(%{phase: :precombat_main, battlefield: [blink], stack: []})

    pruned_blink =
      ActionDedup.prune_redundant_actions(
        [:pass_priority, {:activate_ability, 1330, {:line, 2}}],
        p_blink
      )

    assert pruned_blink == [:pass_priority]

    p_empty_claws =
      base_proj(%{
        phase: :precombat_main,
        battlefield: [],
        stack: [],
        players: put_in(base_proj().players, ["seat1", :hand], [claws])
      })

    pruned_claws =
      ActionDedup.prune_redundant_actions(
        [:pass_priority, {:cast_spell, 1331, %{using: :normal}}],
        p_empty_claws
      )

    assert pruned_claws == [:pass_priority]

    # 6. CoordinatedDecision prunes redundant 2-blocker overblock on 2/1 attacker (1 blocker already kills it with <= dead)
    pyro =
      card(1340, "Viashino Pyromancer",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 1
      )

    lions =
      card(1341, "Savannah Lions",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 1
      )

    sanct =
      card(1342, "Hinterland Sanctifier",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        power: 1,
        toughness: 2
      )

    p_blk =
      base_proj(%{
        active_player_id: "seat2",
        phase: :combat,
        step: :declare_blockers,
        battlefield: [pyro, lions, sanct]
      })

    {:joint, blk_plans} = CoordinatedDecision.plan_blockers(p_blk, [1341, 1342], [1340])

    refute Enum.any?(blk_plans, fn {assign, _, _} -> map_size(assign) == 2 end)
  end

  test "iteration 17: net lifelink gain on blocks, CR 708.5 morph face_up identity, empty-board Oblivion Ring pruning, bounce token/ETB tags, Abzan Charm modal cues" do
    test_pid = self()

    mock_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:v17_req, payload})
      {qkey, qspec} = Enum.at(payload["questions"], 0)
      first = qspec["criteria"] |> Map.keys() |> Enum.sort() |> hd()

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 50},
          "answers" => %{
            qkey => %{"choice" => first, "probabilities" => one_hot(qspec["criteria"], first)}
          }
        })}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: mock_http)

    # 1. Lifelink block shows net positive life gain
    bsa =
      card(1401, "Baneslayer Angel",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        keywords: [:flying, :first_strike, :lifelink],
        power: 5,
        toughness: 5
      )

    thrinax =
      card(1402, "Sprouting Thrinax",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 3,
        toughness: 3
      )

    p_blk =
      base_proj(%{
        active_player_id: "seat2",
        phase: :combat,
        step: :declare_blockers,
        battlefield: [bsa, thrinax]
      })

    {:joint, plans} = CoordinatedDecision.plan_blockers(p_blk, [1401], [1402])

    assert Enum.any?(plans, fn {_a, api, _p} ->
             api =~ "+5 lifelink (net +5 life!)" and api =~ "FREE KILL"
           end)

    # 2. CR 708.5 face_up identity for controller's own morph creature in ModelContext & ActionDedup
    morph_angel =
      card(1410, nil,
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        power: 2,
        toughness: 2,
        face_down?: true
      )
      |> Map.put(:face_up, %{name: "Exalted Angel", power: 4, toughness: 5})

    assert ModelContext.format_object(morph_angel, true) =~ "[face-up: Exalted Angel 4/5]"

    p_morph = base_proj(%{battlefield: [morph_angel]})

    deduped_morph =
      ActionDedup.dedup_legal_actions(
        [:pass_priority, {:special_action, 1410, :turn_face_up, %{}}],
        p_morph,
        fn act, _ -> inspect(act) end
      )

    assert Enum.any?(deduped_morph, fn {_a, api, _p} ->
             api =~ "Turn [#1410] face up -> Exalted Angel (4/5)!"
           end)

    # 3. Empty-board Oblivion Ring pruning
    oring =
      card(1415, "Oblivion Ring",
        controller_id: "seat1",
        zone: :hand,
        types: [:enchantment],
        abilities: [
          %{id: 1, text: "When Oblivion Ring enters, exile another target nonland permanent."},
          %{
            id: 2,
            text:
              "When Oblivion Ring leaves the battlefield, return the exiled card to the battlefield under its owner's control."
          }
        ]
      )

    opp_land = card(1416, "Mountain", controller_id: "seat2", zone: :battlefield, types: [:land])

    p_oring =
      base_proj(%{
        battlefield: [opp_land],
        players: put_in(base_proj().players, ["seat1", :hand], [oring])
      })

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:cast_spell, 1415, %{using: :normal}}],
             p_oring
           ) == [:pass_priority]

    # 4. Bounce target tags: PERMANENTLY DESTROYS TOKEN vs CAUTION re-trigger ETB
    broodmate =
      card(1420, "Broodmate Dragon",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        power: 4,
        toughness: 4,
        abilities: [
          %{
            id: 1,
            text:
              "When Broodmate Dragon enters, create a 4/4 red Dragon creature token with flying."
          }
        ]
      )

    dragon_tok =
      card(1421, "Dragon Token",
        controller_id: "seat2",
        zone: :battlefield,
        kind: :token,
        types: [:creature],
        power: 4,
        toughness: 4
      )
      |> Map.put(:token?, true)

    jace_bounce =
      card(1422, "Jace, the Mind Sculptor", controller_id: "seat1", zone: :stack, types: [])
      |> Map.put(:stack_info, %{
        kind: :activated,
        rules_text: "Return target creature to its owner's hand."
      })

    p_bounce = base_proj(%{battlefield: [broodmate, dragon_tok], stack: [jace_bounce]})

    DecisionClient.answer_prompt(
      p_bounce,
      %{
        kind: :choose_targets,
        message: "Choose target creature",
        options: %{
          legal_targets: [{:object, 1420}, {:object, 1421}],
          min_targets: 1,
          max_targets: 1
        }
      },
      [],
      ctx
    )

    assert_received {:v17_req, b_req}
    b_vals = b_req["questions"]["target"]["criteria"] |> Map.values()
    assert Enum.any?(b_vals, &(&1 =~ "Dragon Token" and &1 =~ "PERMANENTLY DESTROYS TOKEN"))

    assert Enum.any?(
             b_vals,
             &(&1 =~ "Broodmate Dragon" and &1 =~ "CAUTION: bouncing lets opponent re-trigger ETB")
           )

    # 5. Abzan Charm modal cues: EXILES opp power>=3, Defender-only +1/+1 note, card advantage
    caryatid =
      card(1430, "Sylvan Caryatid",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        keywords: [:defender],
        power: 0,
        toughness: 3
      )

    p_abzan = base_proj(%{battlefield: [caryatid, broodmate]})

    DecisionClient.answer_prompt(
      p_abzan,
      %{
        kind: :choose_modes,
        message: "Choose mode",
        options: %{
          legal_modes: [1, 2, 3],
          modes: [
            %{id: 1, text: "Exile target creature with power 3 or greater."},
            %{id: 2, text: "You draw two cards and you lose 2 life."},
            %{id: 3, text: "Distribute two +1/+1 counters among one or two target creatures."}
          ]
        }
      },
      [],
      ctx
    )

    assert_received {:v17_req, m_req}
    m_vals = m_req["questions"]["mode"]["criteria"] |> Map.values()
    assert Enum.any?(m_vals, &(&1 =~ "Exile" and &1 =~ "EXILES opp: Broodmate Dragon"))
    assert Enum.any?(m_vals, &(&1 =~ "draw two cards" and &1 =~ "strong card advantage"))
    assert Enum.any?(m_vals, &(&1 =~ "+1/+1 counters" and &1 =~ "only control Defender creature"))
  end

  test "iteration 18: manland self-tap & fresh-manland pruning, cost-reduced spell effective-cost tags, Vigilance attacker tag" do
    test_pid = self()

    mock_http = fn _u, _h, body ->
      payload = JSON.decode!(body)
      send(test_pid, {:v18_req, payload})
      {qkey, qspec} = Enum.at(payload["questions"], 0)
      first = qspec["criteria"] |> Map.keys() |> Enum.sort() |> hd()

      {:ok,
       {200, [],
        JSON.encode!(%{
          "usage" => %{"input_tokens" => 50},
          "answers" => %{
            qkey => %{"choice" => first, "probabilities" => one_hot(qspec["criteria"], first)}
          }
        })}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test", http_fun: mock_http)

    # 1. Manland self-tap pruning: Celestial Colonnade ({3}{W}{U} = 5 mana) with only 5 lands
    #    total (4 other lands + itself) is pruned; with 6 lands (5 other + itself) is kept!
    colonnade =
      card(1501, "Celestial Colonnade",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:land],
        abilities: [
          %{id: {:line, 1}, text: "{T}: Add {W} or {U}."},
          %{
            id: {:line, 2},
            text:
              "{3}{W}{U}: Until end of turn, Celestial Colonnade becomes a 4/4 white and blue Elemental creature with flying and vigilance. It's still a land."
          }
        ]
      )

    four_lands =
      for i <- 1..4 do
        card(1501 + i, "Island",
          controller_id: "seat1",
          zone: :battlefield,
          types: [:land],
          subtypes: ["Island"],
          abilities: [%{id: 1, text: "{T}: Add {U}."}]
        )
      end

    p_5lands = base_proj(%{battlefield: [colonnade | four_lands], stack: []})

    assert ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 1501, {:line, 2}}],
             p_5lands
           ) == [:pass_priority]

    fifth_other =
      card(1506, "Plains",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:land],
        subtypes: ["Plains"],
        abilities: [%{id: 1, text: "{T}: Add {W}."}]
      )

    p_6lands = base_proj(%{battlefield: [colonnade, fifth_other | four_lands], stack: []})

    assert {:activate_ability, 1501, {:line, 2}} in ActionDedup.prune_redundant_actions(
             [:pass_priority, {:activate_ability, 1501, {:line, 2}}],
             p_6lands
           )

    # 2. Cost-reduced spell tags: Thoughtcast ({4}{U} with 4 artifacts -> 1 mana), Frogmite (FREE 0-mana), Dig Through Time (Delve -> 2 mana)
    artifacts_4 =
      for i <- 1..4 do
        card(1510 + i, "Seat of the Synod",
          controller_id: "seat1",
          zone: :battlefield,
          types: [:artifact, :land],
          abilities: [%{id: 1, text: "{T}: Add {U}."}]
        )
      end

    thoughtcast =
      card(1520, "Thoughtcast",
        controller_id: "seat1",
        zone: :hand,
        types: [:sorcery],
        mana_cost: %{generic: 4, U: 1},
        abilities: [%{id: 1, text: "Affinity for artifacts"}, %{id: 2, text: "Draw two cards."}]
      )

    frogmite =
      card(1521, "Frogmite",
        controller_id: "seat1",
        zone: :hand,
        types: [:artifact, :creature],
        mana_cost: %{generic: 4},
        power: 2,
        toughness: 2,
        abilities: [%{id: 1, text: "Affinity for artifacts"}]
      )

    dig =
      card(1522, "Dig Through Time",
        controller_id: "seat1",
        zone: :hand,
        types: [:instant],
        mana_cost: %{generic: 6, U: 2},
        keywords: [:delve],
        abilities: [%{id: 1, text: "Delve / Look at the top seven cards of your library."}]
      )

    gy_6 = for i <- 1..6, do: card(1530 + i, "Preordain", zone: :graveyard, types: [:sorcery])

    p_aff =
      base_proj(%{
        battlefield: artifacts_4,
        stack: [],
        players:
          base_proj().players
          |> put_in(["seat1", :hand], [thoughtcast, frogmite, dig])
          |> put_in(["seat1", :graveyard], gy_6)
      })

    DecisionClient.choose_action(
      p_aff,
      [
        :pass_priority,
        {:cast_spell, 1520, %{using: :normal}},
        {:cast_spell, 1521, %{using: :normal}},
        {:cast_spell, 1522, %{using: :normal}}
      ],
      [],
      ctx
    )

    assert_received {:v18_req, cr_req}
    cr_vals = cr_req["questions"]["action"]["criteria"] |> Map.values()
    assert Enum.any?(cr_vals, &(&1 =~ "Thoughtcast" and &1 =~ "COST-REDUCED to 1 mana!"))

    assert Enum.any?(
             cr_vals,
             &(&1 =~ "Frogmite" and &1 =~ "FREE 0-mana play via cost reduction!")
           )

    assert Enum.any?(cr_vals, &(&1 =~ "Dig Through Time" and &1 =~ "COST-REDUCED to 2 mana!"))

    # 3. Vigilance attacker plan gets [VIGILANCE — stays untapped to block!]
    col_anim =
      card(1540, "Celestial Colonnade",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:land, :creature],
        keywords: [:flying, :vigilance],
        power: 4,
        toughness: 4
      )

    mantis =
      card(1541, "Mantis Rider",
        controller_id: "seat2",
        zone: :battlefield,
        types: [:creature],
        keywords: [:flying, :vigilance, :haste],
        power: 3,
        toughness: 3
      )

    p_vig =
      base_proj(%{
        phase: :combat,
        step: :declare_attackers,
        battlefield: [col_anim, mantis],
        players: put_in(base_proj().players, ["seat1", :life], 2)
      })

    {:joint, atk_plans} =
      CoordinatedDecision.plan_attackers(p_vig, [1540], [{:player, "seat2"}], fn _, _ ->
        "seat2"
      end)

    assert Enum.any?(atk_plans, fn {_a, api, _p} ->
             api =~ "VIGILANCE — stays untapped to block!"
           end)
  end

  test "local backend plugin runs full recorded match with hidden-info-safe determinizer" do
    {deck1, deck2, setup} = PremeAgents.Demo.setup()

    scorer = fn %{questions: questions, proj: proj, determinize_fn: det_fn} ->
      assert is_map(proj)
      assert is_function(det_fn, 1)

      # Verify determinizer keeps viewer's hand & opponent hand count intact
      # and preserves full {zone, player_id} zone tuples on reshuffled objects
      det_gs = det_fn.(12345)
      opp_id = Enum.find(det_gs.turn_order, &(&1 != proj.viewer_id))

      assert length(det_gs.zones[{:hand, proj.viewer_id}]) ==
               length(proj.players[proj.viewer_id].hand)

      for zone_key <- [{:hand, opp_id}, {:library, opp_id}, {:library, proj.viewer_id}] do
        for oid <- Map.get(det_gs.zones, zone_key, []) do
          assert det_gs.objects[oid].zone == zone_key
        end
      end

      answers =
        Map.new(questions, fn {qk, q} ->
          case q["type"] do
            "noul" ->
              {qk, %{"noul" => 0.75}}

            "score" ->
              {qk, %{"score" => 3.5}}

            "choice" ->
              keys = Map.keys(q["criteria"] || %{})
              p = 1.0 / max(length(keys), 1)
              {qk, %{"probabilities" => Map.new(keys, &{&1, p})}}
          end
        end)

      {:ok, answers}
    end

    {:ok, replay} =
      PremeAgents.record(
        deck1,
        deck2,
        [
          seed: 77,
          max_turns: 12,
          seat1_backend: :local,
          seat1_name: "TestML",
          seat1_model: "preme-ml/test",
          seat1_client_opts: [local_scorer: scorer],
          seat2_backend: :heuristic
        ] ++ setup
      )

    assert replay.seats["seat1"].backend == :local
    assert replay.seats["seat1"].display_name == "TestML"
    assert replay.result.seat_stats["seat1"].fallbacks == 0
    assert replay.result.seat_stats["seat1"].api_calls > 0
  end

  test "prune_unpayable_unsure handles 2-tuple Heritage Druid group-tap bonus mana cleanly" do
    druid =
      card(1601, "Heritage Druid",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        subtypes: ["Elf", "Druid"],
        power: 1,
        toughness: 1,
        abilities: [
          %{id: 1, text: "Tap three untapped Elves you control: Add {G}{G}{G}."}
        ]
      )

    elf2 =
      card(1602, "Nettle Sentinel",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        subtypes: ["Elf", "Warrior"],
        power: 2,
        toughness: 2
      )

    elf3 =
      card(1603, "Elvish Visionary",
        controller_id: "seat1",
        zone: :battlefield,
        types: [:creature],
        subtypes: ["Elf", "Shaman"],
        power: 1,
        toughness: 1
      )

    ezuri =
      card(1604, "Ezuri, Renegade Leader",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        subtypes: ["Elf", "Warrior"],
        mana_cost: %{generic: 1, G: 2}
      )

    crater =
      card(1605, "Craterhoof Behemoth",
        controller_id: "seat1",
        zone: :hand,
        types: [:creature],
        mana_cost: %{generic: 5, G: 3}
      )

    proj =
      base_proj(%{
        battlefield: [druid, elf2, elf3],
        players: %{
          "seat1" => %{
            id: "seat1",
            life: 20,
            hand: [ezuri, crater],
            graveyard: [],
            exile: [],
            library: %{count: 45},
            mana_pool: %{}
          },
          "seat2" => %{
            id: "seat2",
            life: 20,
            hand: [],
            graveyard: [],
            exile: [],
            library: %{count: 45},
            mana_pool: %{}
          }
        }
      })

    cast_ezuri = {:cast_spell, 1604}
    cast_crater = {:cast_spell, 1605}
    actions = [:pass_priority, cast_ezuri, cast_crater]

    kept = ActionDedup.prune_unpayable_unsure(actions, [cast_ezuri, cast_crater], proj, "seat1")
    assert cast_ezuri in kept
    refute cast_crater in kept
  end

  test "combat roles and graveyard owners distinguish otherwise identical options" do
    a = card(201, "Bear", zone: :battlefield, types: [:creature])
    b = %{a | object_id: 202}
    targets = [{:object, 201}, {:object, 202}]

    combat = %{
      attackers: [
        %{attacker_id: 201, blocked?: true, blocked_by: [203]},
        %{attacker_id: 202, blocked?: false, blocked_by: []}
      ]
    }

    proj = base_proj(%{battlefield: [a, b], combat: combat})
    assert length(ActionDedup.dedup_targets(targets, proj)) == 2
    assert length(ActionDedup.dedup_cards([a, b], proj)) == 2
    x = %{a | zone: :graveyard}
    y = %{b | zone: :graveyard, owner_id: "seat2", controller_id: "seat2"}

    gy =
      base_proj()
      |> put_in([:players, "seat1", :graveyard], [x])
      |> put_in([:players, "seat2", :graveyard], [y])

    assert length(ActionDedup.dedup_targets(targets, gy)) == 2
    assert length(ActionDedup.dedup_cards([x, y], gy)) == 2
    casts = [{:cast_spell, 201, %{}}, {:cast_spell, 202, %{}}]
    assert length(ActionDedup.dedup_legal_actions(casts, gy, fn act, _ -> inspect(act) end)) == 2
  end

  test "projected supply and flexible sources preserve payable unsure spells" do
    for {text, n} <- [
          {"Add one mana of any type that a land you control could produce.", 1},
          {"Add one mana of the chosen color.", 1},
          {"Add three mana of any one color.", 3}
        ] do
      src =
        card(900, "Source",
          zone: :battlefield,
          types: [:artifact],
          abilities: [%{text: "{T}: " <> text}]
        )

      spell = card(901, "Spell", mana_cost: %{R: n})
      proj = put_in(base_proj(%{battlefield: [src]}), [:players, "seat1", :hand], [spell])
      cast = {:cast_spell, 901, %{}}
      assert [cast] == ActionDedup.prune_unpayable_unsure([cast], [cast], proj, "seat1")

      supplied =
        put_in(%{proj | battlefield: []}, [:players, "seat1", :mana_supply], %{
          untapped_sources: n,
          R: n
        })

      assert [cast] == ActionDedup.prune_unpayable_unsure([cast], [cast], supplied, "seat1")
    end
  end

  test "history counts a multi-blocker once and reports only independent life changes" do
    blocker = %{object_id: 5, name: "Wall"}

    events = [
      %{
        type: :declare_blockers,
        player_id: "seat1",
        blockers: [%{blocker: blocker, attacker: 1}, %{blocker: blocker, attacker: 2}]
      },
      %{
        type: :deal_damage,
        amount: 3,
        source: %{name: "Bolt"},
        target: %{kind: :player, player_id: "seat1"}
      },
      %{type: :life_change, player_id: "seat1", delta: -3, new_life: 17, reason: :damage},
      %{type: :life_change, player_id: "seat1", delta: -2, new_life: 15, reason: :cost},
      %{type: :life_change, player_id: "seat1", delta: 1, new_life: 16, reason: :lifelink}
    ]

    text = ModelContext.format_view(base_proj(), %{}, events)
    assert text =~ "seat1 blocked (1)"
    assert text =~ "Bolt dealt 3 to seat1"
    refute text =~ "lost 3 life"
    assert text =~ "lost 2 life (now 15)"
    assert text =~ "gained 1 life (now 16)"
  end

  test "one flexible source plus colorless mana cannot cover two red pips" do
    src =
      card(900, "Prism", zone: :battlefield, types: [:artifact])
      |> Map.put(:repeatable_mana_colors, [:any, :R, :G, :B, :W, :U])

    spell = card(901, "Spell", mana_cost: %{R: 2})

    proj =
      base_proj(%{battlefield: [src]})
      |> put_in([:players, "seat1", :hand], [spell])
      |> put_in([:players, "seat1", :mana_pool], %{C: 1})
      |> put_in([:players, "seat1", :mana_supply], %{untapped_sources: 1, R: 1, any: 1})

    cast = {:cast_spell, 901, %{}}
    assert [] == ActionDedup.prune_unpayable_unsure([cast], [cast], proj, "seat1")
  end

  test "stack targets keep otherwise identical objects separate during deduplication" do
    g1 = card(301, "Goblin", zone: :battlefield, types: [:creature], power: 2, toughness: 2)
    g2 = %{g1 | object_id: 302}
    g3 = %{g1 | object_id: 303}

    for shock_stack <- [
          [
            %{
              object_id: 500,
              name: "Shock",
              zone: :stack,
              controller_id: "seat2",
              stack_info: %{
                kind: :spell,
                targets: [%{kind: :object, object_id: 302, name: "Goblin", hidden?: false}]
              }
            }
          ],
          [
            %{
              object_id: 501,
              name: "Shock",
              zone: :stack,
              controller_id: "seat2",
              targets: [{:object, 302}],
              stack_info: %{kind: :spell, targets: [{:object, 302}]}
            }
          ]
        ] do
      proj = base_proj(%{battlefield: [g1, g2], stack: shock_stack})

      assert [{{:object, 301}, 1}, {{:object, 302}, 1}] ==
               ActionDedup.dedup_targets([{:object, 301}, {:object, 302}], proj)

      assert [{g1, 1}, {g2, 1}] == ActionDedup.dedup_cards([g1, g2], proj)

      # Untargeted identical copies still collapse, while the targeted copy stays distinct.
      proj_three = %{proj | battlefield: [g1, g2, g3]}

      assert [{{:object, 301}, 2}, {{:object, 302}, 1}] ==
               ActionDedup.dedup_targets(
                 [{:object, 301}, {:object, 302}, {:object, 303}],
                 proj_three
               )
    end
  end

  test "combat view renders blocked_by blockers and combat status accurately" do
    atk1 =
      card(401, "Grizzly Bears", zone: :battlefield, types: [:creature], power: 2, toughness: 2)

    atk2 =
      card(402, "Savannah Lions", zone: :battlefield, types: [:creature], power: 2, toughness: 1)

    atk3 = card(403, "Watchwolf", zone: :battlefield, types: [:creature], power: 3, toughness: 3)
    atk4 = card(404, "Isamaru", zone: :battlefield, types: [:creature], power: 2, toughness: 2)

    blk =
      card(405, "Wall of Omens",
        zone: :battlefield,
        controller_id: "seat2",
        owner_id: "seat2",
        types: [:creature],
        power: 0,
        toughness: 4
      )

    combat = %{
      attackers: [
        %{attacker_id: 401, target: {:player, "seat2"}, blocked?: true, blocked_by: [405]},
        %{attacker_id: 402, target: {:player, "seat2"}, blocked?: true, blocked_by: []},
        %{
          attacker_id: 403,
          target: {:player, "seat2"},
          blocked?: false,
          unblocked?: false,
          blocked_by: []
        },
        %{
          attacker_id: 404,
          target: {:player, "seat2"},
          blocked?: false,
          unblocked?: true,
          blocked_by: []
        }
      ]
    }

    proj =
      base_proj(%{
        phase: :combat,
        step: :declare_blockers,
        battlefield: [atk1, atk2, atk3, atk4, blk],
        combat: combat
      })

    text = ModelContext.format_view(proj, %{}, [])
    assert text =~ "COMBAT:"
    assert text =~ "Grizzly Bears"
    assert text =~ "(blocked by [#405] Wall of Omens 0/4)"
    assert text =~ "Savannah Lions"
    assert text =~ "(blocked)"
    assert text =~ "Watchwolf"
    assert text =~ "(blocks pending)"
    assert text =~ "Isamaru"
    assert text =~ "(unblocked)"

    # ActionDedup also recognizes blocked_by when preserving combat regeneration during declare_blockers.
    regen_bear =
      %{
        atk1
        | abilities: [%{id: :r1, text: "{G}: Regenerate Grizzly Bears."}]
      }

    proj_regen = %{proj | battlefield: [regen_bear, blk]}
    regen_act = {:activate_ability, 401, :r1}

    assert regen_act in ActionDedup.prune_redundant_actions(
             [:pass_priority, regen_act],
             proj_regen
           )
  end

  test "mana_supply colour floor combines with pool, lifts lower estimates, and never double-counts" do
    mtn =
      card(910, "Mountain",
        zone: :battlefield,
        types: [:land],
        supertypes: [:basic],
        subtypes: ["Mountain"]
      )

    rr_spell = card(911, "Double Red", mana_cost: %{R: 2})
    rrr_spell = card(912, "Triple Red", mana_cost: %{R: 3})
    u_spell = card(913, "Blue Spell", mana_cost: %{U: 1})
    cast_rr = {:cast_spell, 911, %{}}
    cast_rrr = {:cast_spell, 912, %{}}
    cast_u = {:cast_spell, 913, %{}}

    # 1. Floating pool + mana_supply colour floor combine for {R}{R}.
    pool_and_supply =
      base_proj(%{battlefield: []})
      |> put_in([:players, "seat1", :hand], [rr_spell])
      |> put_in([:players, "seat1", :mana_pool], %{R: 1})
      |> put_in([:players, "seat1", :mana_supply], %{untapped_sources: 1, R: 1})

    assert [cast_rr] ==
             ActionDedup.prune_unpayable_unsure([cast_rr], [cast_rr], pool_and_supply, "seat1")

    # 2. Existing battlefield Mountain (1 R) is raised to 2 R by mana_supply floor of 2.
    bf_and_higher_supply =
      base_proj(%{battlefield: [mtn]})
      |> put_in([:players, "seat1", :hand], [rr_spell])
      |> put_in([:players, "seat1", :mana_supply], %{untapped_sources: 2, R: 2})

    assert [cast_rr] ==
             ActionDedup.prune_unpayable_unsure(
               [cast_rr],
               [cast_rr],
               bf_and_higher_supply,
               "seat1"
             )

    # 3. mana_supply acts as a floor, NOT additive: 1 Mountain + supply R=1 + floating {C} cannot pay {R}{R}.
    no_double_count =
      base_proj(%{battlefield: [mtn]})
      |> put_in([:players, "seat1", :hand], [rr_spell])
      |> put_in([:players, "seat1", :mana_pool], %{C: 1})
      |> put_in([:players, "seat1", :mana_supply], %{untapped_sources: 1, R: 1})

    assert [] ==
             ActionDedup.prune_unpayable_unsure([cast_rr], [cast_rr], no_double_count, "seat1")

    # 4. Five-color source ("any") + opaque second R source in supply covers {R}{R} but not {R}{R}{R}.
    prism =
      card(914, "Prism", zone: :battlefield, types: [:artifact])
      |> Map.put(:repeatable_mana_colors, [:any, :R, :G, :B, :W, :U])

    prism_plus_opaque_r =
      base_proj(%{battlefield: [prism]})
      |> put_in([:players, "seat1", :hand], [rr_spell, rrr_spell])
      |> put_in([:players, "seat1", :mana_pool], %{C: 1})
      |> put_in([:players, "seat1", :mana_supply], %{untapped_sources: 2, R: 2, any: 1})

    assert [cast_rr] ==
             ActionDedup.prune_unpayable_unsure(
               [cast_rr, cast_rrr],
               [cast_rr, cast_rrr],
               prism_plus_opaque_r,
               "seat1"
             )

    # 5. Other colours (e.g. :U) are also covered by the mana_supply floor.
    blue_supply =
      base_proj(%{battlefield: []})
      |> put_in([:players, "seat1", :hand], [u_spell])
      |> put_in([:players, "seat1", :mana_supply], %{untapped_sources: 1, U: 1})

    assert [cast_u] ==
             ActionDedup.prune_unpayable_unsure([cast_u], [cast_u], blue_supply, "seat1")
  end

  test "ModelContext.append_recent_events filters noise before trimming and keeps turn markers" do
    t1 = %{type: :turn_started, turn_number: 1}

    atk = %{
      type: :declare_attackers,
      player_id: "seat2",
      attackers: [%{attacker: 1, target: "seat1"}]
    }

    dmg = %{
      type: :deal_damage,
      amount: 2,
      source: %{name: "Bear"},
      target: %{kind: :player, player_id: "seat1"}
    }

    noise =
      for i <- 1..100 do
        if rem(i, 2) == 0,
          do: %{type: :tap_permanent, object_id: i},
          else: %{type: :step_changed, step: :upkeep}
      end

    retained =
      []
      |> ModelContext.append_recent_events([t1, atk, dmg])
      |> ModelContext.append_recent_events(noise)

    text = ModelContext.format_view(base_proj(), %{}, retained)
    assert text =~ "T1: seat2 attacked (1); Bear dealt 2 to seat1"
  end

  test "history keeps turn markers when trimming, collapses empty turns, expands past 14, and notes cuts past 80" do
    dm = fn i ->
      %{
        type: :deal_damage,
        amount: i,
        source: %{name: "S"},
        target: %{kind: :player, player_id: "seat1"}
      }
    end

    # 1. Turn marker is preserved at the head when earlier plays from the same turn are trimmed.
    trimmed_single =
      ModelContext.append_recent_events(
        [],
        [%{type: :turn_started, turn_number: 3}] ++ Enum.map(1..15, dm),
        10
      )

    assert [%{type: :turn_started, turn_number: 3} | rest] = trimmed_single
    assert length(rest) == 10
    txt_t3 = ModelContext.format_view(base_proj(), %{}, trimmed_single)
    assert txt_t3 =~ "RECENT PLAYS:\n  T3: S dealt 6 to seat1;"
    refute txt_t3 =~ "S dealt 5 to seat1"

    # Multi-turn trim keeps the turn marker for surviving earlier-turn plays as well as the later turn.
    trimmed_multi =
      ModelContext.append_recent_events(
        [],
        [%{type: :turn_started, turn_number: 3}] ++
          Enum.map(1..6, dm) ++
          [%{type: :turn_started, turn_number: 4}] ++ Enum.map(7..12, dm),
        10
      )

    txt_multi = ModelContext.format_view(base_proj(), %{}, trimmed_multi)
    assert txt_multi =~ "T3: S dealt 4 to seat1; S dealt 5 to seat1; S dealt 6 to seat1"
    assert txt_multi =~ "T4: S dealt 7 to seat1;"

    # 2. Empty turns with no plays collapse so they don't consume retention slots and evict real plays.
    empty_turns =
      [%{type: :turn_started, turn_number: 1}, dm.(1)] ++
        Enum.map(2..10, &%{type: :turn_started, turn_number: &1}) ++ [dm.(2)]

    collapsed = ModelContext.append_recent_events([], empty_turns, 5)
    txt_collapsed = ModelContext.format_view(base_proj(), %{}, collapsed)
    assert txt_collapsed =~ "T1: S dealt 1 to seat1"
    assert txt_collapsed =~ "T10: S dealt 2 to seat1"

    # 3. min_recent_plays expands past the default 14 plays (up to 80) without omitting unseen plays.
    fifty = [%{type: :turn_started, turn_number: 5}] ++ Enum.map(1..50, dm)
    kept_50 = ModelContext.append_recent_events([], fifty)

    default_txt = ModelContext.format_view(base_proj(), %{}, kept_50)
    refute default_txt =~ "S dealt 36 to seat1"
    assert default_txt =~ "S dealt 37 to seat1"
    assert default_txt =~ "S dealt 50 to seat1"
    refute default_txt =~ "earlier"

    expanded_txt = ModelContext.format_view(base_proj(), %{min_recent_plays: 50}, kept_50)
    assert expanded_txt =~ "T5: S dealt 1 to seat1"
    assert expanded_txt =~ "S dealt 50 to seat1"
    refute expanded_txt =~ "earlier"

    # 4. Beyond 80 unseen plays, retain the last 80, keep the turn marker, and note the exact omission count.
    hundred = [%{type: :turn_started, turn_number: 7}] ++ Enum.map(1..100, dm)
    kept_100 = ModelContext.append_recent_events([], hundred)
    cut_txt = ModelContext.format_view(base_proj(), %{min_recent_plays: 100}, kept_100)
    assert cut_txt =~ "(+20 more earlier)"
    assert cut_txt =~ "T7: S dealt 21 to seat1"
    assert cut_txt =~ "S dealt 100 to seat1"
    refute cut_txt =~ "S dealt 20 to seat1"
  end

  test "history counts face-down blockers individually while deduplicating face-up multi-blockers" do
    wall = %{object_id: 5, name: "Wall"}

    events_nil = [
      %{
        type: :declare_blockers,
        player_id: "seat1",
        blockers: [%{blocker: nil, attacker: 1}, %{blocker: nil, attacker: 2}]
      }
    ]

    assert ModelContext.format_view(base_proj(), %{}, events_nil) =~ "seat1 blocked (2)"

    events_nil_oid = [
      %{
        type: :declare_blockers,
        player_id: "seat1",
        blockers: [
          %{blocker: %{object_id: nil, name: nil}, attacker: 1},
          %{blocker: %{object_id: nil, name: nil}, attacker: 2}
        ]
      }
    ]

    assert ModelContext.format_view(base_proj(), %{}, events_nil_oid) =~ "seat1 blocked (2)"

    events_mixed = [
      %{
        type: :declare_blockers,
        player_id: "seat1",
        blockers: [
          %{blocker: wall, attacker: 1},
          %{blocker: wall, attacker: 2},
          %{blocker: nil, attacker: 3},
          %{blocker: nil, attacker: 4}
        ]
      }
    ]

    assert ModelContext.format_view(base_proj(), %{}, events_mixed) =~ "seat1 blocked (3)"

    # One face-down creature blocking two attackers has one object_id (name: nil) -> blocked (1)
    events_fd_same_oid = [
      %{
        type: :declare_blockers,
        player_id: "seat1",
        blockers: [
          %{blocker: %{object_id: 96, name: nil}, attacker: %{object_id: 1, name: "A1"}},
          %{blocker: %{object_id: 96, name: nil}, attacker: %{object_id: 2, name: "A2"}}
        ]
      }
    ]

    assert ModelContext.format_view(base_proj(), %{}, events_fd_same_oid) =~ "seat1 blocked (1)"

    # Raw DeclareBlockers annotation resolves nil blocker refs accurately for both 1x2 and 2x1
    raw_one = %Preme.Events.DeclareBlockers{player_id: "seat1", blockers: %{96 => [1, 2]}}
    raw_two = %Preme.Events.DeclareBlockers{player_id: "seat1", blockers: %{96 => [1], 97 => [2]}}

    projected_nil = [
      %{
        type: :declare_blockers,
        player_id: "seat1",
        blockers: [
          %{blocker: nil, attacker: %{object_id: 1, name: "A1"}},
          %{blocker: nil, attacker: %{object_id: 2, name: "A2"}}
        ]
      }
    ]

    annotated_one = ModelContext.annotate_declare_blockers(projected_nil, [raw_one])
    annotated_two = ModelContext.annotate_declare_blockers(projected_nil, [raw_two])
    assert ModelContext.format_view(base_proj(), %{}, annotated_one) =~ "seat1 blocked (1)"
    assert ModelContext.format_view(base_proj(), %{}, annotated_two) =~ "seat1 blocked (2)"
    # Preserves secrecy: face-down blocker name remains nil
    assert Enum.all?(hd(annotated_one).blockers, &is_nil(&1.blocker.name))

    # format_view also resolves anonymous nil blocker refs from current proj.combat
    proj_combat_one =
      base_proj(%{
        combat: %{
          attackers: [
            %{attacker_id: 1, blocked_by: [96]},
            %{attacker_id: 2, blocked_by: [96]}
          ]
        }
      })

    proj_combat_two =
      base_proj(%{
        combat: %{
          attackers: [
            %{attacker_id: 1, blocked_by: [96]},
            %{attacker_id: 2, blocked_by: [97]}
          ]
        }
      })

    assert ModelContext.format_view(proj_combat_one, %{}, projected_nil) =~ "seat1 blocked (1)"
    assert ModelContext.format_view(proj_combat_two, %{}, projected_nil) =~ "seat1 blocked (2)"
  end

  test "dedup distinguishes targets_by_slot, targeted Auras on identical hosts, and stack ability sources" do
    g1 = card(301, "Goblin", zone: :battlefield, types: [:creature], power: 2, toughness: 2)
    g2 = %{g1 | object_id: 302}
    g3 = %{g1 | object_id: 303}

    # 1. targets_by_slot only (with empty flat targets list) still keeps the targeted object separate.
    slot_spell = %{
      object_id: 510,
      name: "Shock",
      zone: :stack,
      controller_id: "seat2",
      stack_info: %{
        kind: :spell,
        targets: [],
        targets_by_slot: %{
          target_1: [%{kind: :object, object_id: 302, name: "Goblin", hidden?: false}]
        }
      }
    }

    assert [{{:object, 301}, 1}, {{:object, 302}, 1}] ==
             ActionDedup.dedup_targets(
               [{:object, 301}, {:object, 302}],
               base_proj(%{battlefield: [g1, g2], stack: [slot_spell]})
             )

    # 2. Identical creatures enchanted with identical Auras stay separate when one Aura is targeted.
    aura = fn id, host ->
      card(id, "Rancor", zone: :battlefield, types: [:enchantment], attached_to: host)
    end

    disenchant = %{
      object_id: 511,
      name: "Disenchant",
      zone: :stack,
      controller_id: "seat2",
      stack_info: %{
        kind: :spell,
        targets: [%{kind: :object, object_id: 312, name: "Rancor", hidden?: false}],
        targets_by_slot: %{}
      }
    }

    proj_auras =
      base_proj(%{
        battlefield: [g1, g2, aura.(311, 301), aura.(312, 302)],
        stack: [disenchant]
      })

    assert [{{:object, 301}, 1}, {{:object, 302}, 1}] ==
             ActionDedup.dedup_targets([{:object, 301}, {:object, 302}], proj_auras)

    # A third creature with an untargeted Rancor still collapses with g1, while g2 stays separate.
    proj_three_auras = %{
      proj_auras
      | battlefield: [g1, g2, g3, aura.(311, 301), aura.(312, 302), aura.(313, 303)]
    }

    assert [{{:object, 301}, 2}, {{:object, 302}, 1}] ==
             ActionDedup.dedup_targets(
               [{:object, 301}, {:object, 302}, {:object, 303}],
               proj_three_auras
             )

    # 3. Identical creatures stay separate when one is the source of an ability on the stack.
    firebreathing = %{
      object_id: 512,
      name: "Goblin",
      zone: :stack,
      controller_id: "seat1",
      stack_info: %{
        kind: :activated,
        source: %{kind: :object, object_id: 302, name: "Goblin", hidden?: false},
        ability_id: :pump,
        targets: [],
        targets_by_slot: %{}
      }
    }

    assert [{{:object, 301}, 1}, {{:object, 302}, 1}] ==
             ActionDedup.dedup_targets(
               [{:object, 301}, {:object, 302}],
               base_proj(%{battlefield: [g1, g2], stack: [firebreathing]})
             )
  end
end
