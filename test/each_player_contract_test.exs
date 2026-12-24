defmodule PremeAgents.EachPlayerContractTest do
  @moduledoc """
  D6 P6-contract tests for `PremeAgents` across all 14 `Preme.Effects.EachPlayer`
  questions (18 grid cases) in 3-player fixtures plus 2-seat recorded games:

    * public `earlier_choices` ordering and rendering under `EARLIER PUBLIC CHOICES:`
    * private choice redaction (CR 101.4a) and hidden-card swap invariance
    * mixed public/private `Unless` alternatives, automatic (`auto?: true`) answers,
      earlier player departure (`:concede`), and non-acting observer projections
    * `KeepPerType` without `previous_choices`
    * `Determinize.sample/4` pinning public reveals and rejecting hidden batches
    * real 2-seat `Recorder` + `Replay` round-trip for multi-player `:confirm_may`
    * `:choose_new_targets` clean fallback and `stable_keywords/1` sorting on
      `library.top` and `pending_prompt` cards
  """

  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Determinize, Engine, ManaCost, Projection, Zones}
  alias Preme.Deck.Pool
  alias Preme.Effects.{EachPlayer, VM}
  alias PremeAgents.{DecisionClient, Replay}
  alias PremeAgents.Decks.Deck

  @expected_question_count 14
  @expected_grid_cases 18

  defp discovered_questions do
    {:ok, modules} = :application.get_key(:preme, :modules)

    modules
    |> Enum.filter(fn mod ->
      behaviours =
        mod.module_info(:attributes)
        |> Keyword.get_values(:behaviour)
        |> List.flatten()

      EachPlayer in behaviours
    end)
    |> Enum.sort()
  end

  defp card(name, types, opts \\ []) do
    %CardDefinition{
      oracle_id: "d6-ep-#{name}",
      name: name,
      layout: "normal",
      types: types,
      subtypes: Keyword.get(opts, :subtypes, []),
      mana_cost: %{},
      mana_value: Keyword.get(opts, :mv, 1),
      power: if(:creature in types, do: 2, else: nil),
      toughness: if(:creature in types, do: 2, else: nil),
      supported?: true,
      abilities: Keyword.get(opts, :abilities, [])
    }
  end

  defp three_player_state(active_player_id), do: three_player_state(active_player_id, [])

  defp three_player_state(active_player_id, opts) do
    swap_tag = Keyword.get(opts, :swap_tag, "")
    c1 = card("BearA", [:creature])
    c2 = card("BearB", [:creature])
    art = card("Relic", [:artifact])
    land = card("Plains", [:land], subtypes: ["Plains"])
    deep_a = card("DeepCardA#{swap_tag}", [:artifact])
    deep_b = card("DeepCardB#{swap_tag}", [:artifact])

    player_spec = fn tag, pid ->
      # Allow swapping unrelated hidden cards in non-viewer hands and deeper libraries.
      h_suffix = if Keyword.get(opts, :swap_hidden_for) == pid, do: "", else: swap_tag

      %{
        battlefield: [
          %{card_def: card("#{tag}BearA", [:creature]), tapped?: true},
          %{card_def: card("#{tag}BearB", [:creature]), tapped?: true},
          %{card_def: art, tapped?: false},
          %{card_def: land, tapped?: false}
        ],
        hand: [
          %{card_def: card("#{tag}SecretHandA#{h_suffix}", [:creature])},
          %{card_def: card("#{tag}SecretHandB#{h_suffix}", [:creature])}
        ],
        graveyard: [%{card_def: c1}, %{card_def: c2}],
        library: [
          %{card_def: card("#{tag}SecretLibA", [:creature])},
          %{card_def: card("#{tag}SecretLibB", [:creature])},
          %{card_def: deep_a},
          %{card_def: deep_b}
        ]
      }
    end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: active_player_id,
        step: :precombat_main,
        seed: 42,
        players: %{
          alice: player_spec.("Alice", :alice),
          bob: player_spec.("Bob", :bob),
          carol: player_spec.("Carol", :carol)
        }
      })

    state
  end

  defp start_op(state, op) do
    src =
      Enum.find(state.zones.battlefield, fn oid ->
        o = state.objects[oid]
        o.controller_id == :alice and o.base.name == "AliceBearA"
      end)

    VM.run(state, op, %{controller_id: :alice, source_object_id: src})
  end

  defp grid_specs do
    [
      %{
        id: :sacrifice,
        module: EachPlayer.Sacrifice,
        op: {:choose_and_sacrifice, :each_player, {:type, :creature}, 1},
        mode: :first_cand,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :untap,
        module: EachPlayer.Untap,
        op:
          {:choose_and_untap, :each_player, {:and, [{:type, :creature}, {:controller, :you}]},
           {:up_to, 1}},
        mode: :first_cand,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :keep_per_type,
        module: EachPlayer.KeepPerType,
        op: {:choose_keep_per_type_and_sacrifice, :each_player, [:creature, :land]},
        mode: :keep_first,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :discard,
        module: EachPlayer.Discard,
        op: {:discard_cards, :each_player, 1},
        mode: :first_hand,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :choose_and_move_public,
        module: EachPlayer.ChooseAndMove,
        op:
          {:choose_and_move, :each_player, :your_graveyard, {:type, :creature}, :hand,
           %{min: 1, max: 1, prompt_reason: :return}},
        mode: :first_cand,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :choose_and_move_hand,
        module: EachPlayer.ChooseAndMove,
        op:
          {:choose_and_move, :each_player, :your_hand, {:type, :creature}, :graveyard,
           %{min: 1, max: 1, prompt_reason: :choose}},
        mode: :first_cand,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :choose_and_move_named,
        module: EachPlayer.ChooseAndMove,
        op:
          {:choose_and_move, :controller, :battlefield, :self, :hand,
           %{min: 0, max: 1, prompt_reason: :return}},
        mode: :may_true,
        public?: true,
        multi_seat?: false
      },
      %{
        id: :unless_sacrifice,
        module: EachPlayer.Unless,
        op:
          {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 3},
           [%{option: :sacrifice, kind: :sacrifice, filter: {:type, :creature}, count: 1}]},
        mode: :unless_alt,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :unless_discard,
        module: EachPlayer.Unless,
        op:
          {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 3},
           [%{option: :discard, kind: :discard, filter: {:type, :creature}, count: 1}]},
        mode: :unless_alt,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :may,
        module: EachPlayer.May,
        op: {:may, :each_player, {:change_life, :gain, :controller, 2}},
        mode: :may_true,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :library_position,
        module: EachPlayer.LibraryPosition,
        op:
          {:move_zone,
           {:objects_in, :battlefield,
            {:and,
             [
               {:type, :creature},
               {:or, [{:name, "AliceBearA"}, {:name, "BobBearA"}, {:name, "CarolBearA"}]}
             ]}}, :library, %{position: :owner_choice}},
        mode: :lib_bottom,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :reveal_hand,
        module: EachPlayer.RevealHand,
        op: {:reveal_hand_and_choose_discard, :controller, :each_opponent, {:type, :creature}},
        mode: :first_cand,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :scry,
        module: EachPlayer.Scry,
        op: {:scry, :each_player, 2},
        mode: :scry_bottom_first,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :surveil,
        module: EachPlayer.Surveil,
        op: {:surveil, :each_player, 2},
        mode: :surveil_gy_first,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :search_library,
        module: EachPlayer.SearchLibrary,
        op:
          {:search_library, :each_player, {:type, :creature},
           %{max: 1, destination: :hand, shuffle?: false}},
        mode: :first_cand,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :look_top_and_pick_hidden,
        module: EachPlayer.LookTopAndPick,
        op:
          {:look_top_and_pick, :each_player, 2, {:type, :creature},
           %{max: 1, up_to?: false, destination: :hand, rest_destination: :graveyard}},
        mode: :first_cand,
        public?: false,
        multi_seat?: true
      },
      %{
        id: :look_top_and_pick_public,
        module: EachPlayer.LookTopAndPick,
        op:
          {:look_top_and_pick, :each_player, 2, {:type, :creature},
           %{
             max: 1,
             up_to?: true,
             reveal_all?: true,
             destination: :hand,
             rest_destination: :graveyard
           }},
        mode: :first_cand,
        public?: true,
        multi_seat?: true
      },
      %{
        id: :order_library_cards,
        module: EachPlayer.OrderLibraryCards,
        op:
          {:look_top_and_pick, :each_player, 2, :card,
           %{max: 0, rest_destination: :bottom_any_order}},
        mode: :reverse_cards,
        public?: false,
        multi_seat?: true
      }
    ]
  end

  defp legal_answer(prompt, mode) do
    opts = prompt.options

    case {mode, prompt.kind} do
      {_, :order_graveyard_cards} -> opts.cards
      {:first_cand, _} -> [hd(opts.candidates)]
      {:first_hand, _} -> [hd(opts.hand)]
      {:keep_first, _} -> Map.new(opts.candidates_by_type, fn {t, [id | _]} -> {t, id} end)
      {:may_true, _} -> true
      {:lib_bottom, _} -> :bottom
      {:scry_bottom_first, _} -> %{top: tl(opts.cards), bottom: [hd(opts.cards)]}
      {:surveil_gy_first, _} -> %{top: tl(opts.cards), graveyard: [hd(opts.cards)]}
      {:reverse_cards, _} -> Enum.reverse(opts.cards)
      {:unless_alt, :choose_option} -> hd(opts.options)
      {:unless_alt, :sacrifice_objects} -> [hd(opts.candidates)]
      {:unless_alt, :discard} -> [hd(opts.hand)]
    end
  end

  defp advance_one_seat({:awaiting_input, pid, prompt, state, _}, mode) do
    ans = legal_answer(prompt, mode)
    res = Engine.handle_action(state, pid, {:respond, prompt.id, ans})

    case res do
      {:awaiting_input, ^pid, p2, s2, _} when mode == :unless_alt ->
        Engine.handle_action(s2, pid, {:respond, p2.id, legal_answer(p2, mode)})

      other ->
        other
    end
  end

  defp deterministic_client_ctx(capture_pid \\ nil) do
    scorer = fn req ->
      if capture_pid, do: send(capture_pid, {:captured_req, req})

      {:ok,
       Map.new(req.questions, fn {qk, q} ->
         val =
           case q["type"] do
             "choice" ->
               ks = q["criteria"] |> Map.keys() |> Enum.sort()
               pick = hd(ks)
               %{"probabilities" => Map.new(ks, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}

             "noul" ->
               %{"noul" => 0.8}

             "score" ->
               %{"score" => 1.0}
           end

         {qk, val}
       end)}
    end

    DecisionClient.new_ctx(
      backend: :local,
      model: "d6-contract-local",
      local_scorer: scorer,
      temperature: 0.0
    )
  end

  defp ask_client(state, pid) do
    proj = Projection.for_player(state, pid)
    prompt = proj.pending_prompt
    ctx = deterministic_client_ctx()
    {ans, trace, _next_ctx} = DecisionClient.answer_prompt(proj, prompt, [], ctx)
    {proj, prompt, ans, trace}
  end

  defp trace_requests(nil), do: []
  defp trace_requests(%{prompt_requests: reqs}) when is_list(reqs), do: reqs
  defp trace_requests(_), do: []

  test "all 14 EachPlayer questions (18 cases) honor earlier_choices, redaction, observer views, and valid answers" do
    discovered = discovered_questions()
    specs = grid_specs()
    assert length(discovered) == @expected_question_count
    assert length(specs) == @expected_grid_cases
    assert Enum.uniq(Enum.map(specs, & &1.module)) |> Enum.sort() == discovered

    for spec <- specs do
      s0 = three_player_state(:alice)
      {:awaiting_input, p1_pid, _raw_p1, s1, _} = res1 = start_op(s0, spec.op)

      # Stage 0: first prompted player sees earlier_choices == [] and no EARLIER PUBLIC CHOICES block
      {proj1, prompt1, ans1, dec1} = ask_client(s1, p1_pid)
      assert prompt1.options.earlier_choices == []
      refute Map.has_key?(prompt1.options, :previous_choices)

      for pr <- trace_requests(dec1) do
        refute pr.observation =~ "EARLIER PUBLIC CHOICES:"
      end

      # Observer projections for non-acting seats stay minimal (waiting_for, kind, source only).
      for obs <- [:alice, :bob, :carol] -- [p1_pid] do
        obs_proj = Projection.for_player(s1, obs)
        assert Map.keys(obs_proj.pending_prompt) |> Enum.sort() == [:kind, :source, :waiting_for]
        assert obs_proj.pending_prompt.waiting_for == p1_pid
      end

      # DecisionClient's answer must be legal in frozen P6 (except KeepPerType single-choice auto)
      assert match?(
               {:ok, _, _},
               case Engine.handle_action(s1, p1_pid, {:respond, prompt1.id, ans1}) do
                 {:awaiting_input, _, _, _, _} = ok -> {:ok, ok, []}
                 {:ok, _, _} = ok -> ok
                 other -> other
               end
             ),
             "DecisionClient produced illegal answer #{inspect(ans1)} for #{spec.id}"

      if spec.multi_seat? do
        {:awaiting_input, p2_pid, _raw_p2, s2, _} = advance_one_seat(res1, spec.mode)
        {_proj2, prompt2, ans2, dec2} = ask_client(s2, p2_pid)
        refute Map.has_key?(prompt2.options, :previous_choices)

        if spec.public? do
          assert [%{player_id: ^p1_pid, choice: _}] = prompt2.options.earlier_choices
          reqs2 = trace_requests(dec2)
          assert reqs2 != []

          for pr <- reqs2 do
            assert pr.observation =~ "EARLIER PUBLIC CHOICES:"
            assert pr.observation =~ "#{p1_pid}:"
          end
        else
          assert prompt2.options.earlier_choices == []

          for pr <- trace_requests(dec2) do
            refute pr.observation =~ "EARLIER PUBLIC CHOICES:"
          end
        end

        assert match?(
                 {:ok, _, _},
                 case Engine.handle_action(s2, p2_pid, {:respond, prompt2.id, ans2}) do
                   {:awaiting_input, _, _, _, _} = ok -> {:ok, ok, []}
                   {:ok, _, _} = ok -> ok
                   other -> other
                 end
               ),
               "DecisionClient produced illegal stage-1 answer #{inspect(ans2)} for #{spec.id}"
      end

      # Stage 0 projection + DecisionClient prompt invariance under unrelated hidden-card swaps
      s0_swapped = three_player_state(:alice, swap_tag: "_ALT", swap_hidden_for: p1_pid)
      {:awaiting_input, ^p1_pid, _, s1_swapped, _} = start_op(s0_swapped, spec.op)

      # Only compare when the prompt does not expose opponent hidden cards (RevealHand) or deep library (SearchLibrary)
      if spec.id not in [:reveal_hand, :search_library] do
        {proj1_b, _p1_b, _ans1_b, dec1_b} = ask_client(s1_swapped, p1_pid)
        assert proj1 == proj1_b

        assert Enum.map(
                 trace_requests(dec1),
                 &{&1.observation, &1.questions, &1.offered_actions}
               ) ==
                 Enum.map(
                   trace_requests(dec1_b),
                   &{&1.observation, &1.questions, &1.offered_actions}
                 )
      end
    end
  end

  test "mixed public/private Unless exposes only public earlier answers in exact order" do
    op =
      {:unless_player_acts, :each_player, %{option: :lose_life, kind: :lose_life, amount: 3},
       [
         %{option: :sacrifice, kind: :sacrifice, filter: {:type, :creature}, count: 1},
         %{option: :discard, kind: :discard, filter: {:type, :creature}, count: 1}
       ]}

    s0 = three_player_state(:alice)
    {:awaiting_input, :alice, p_a1, s_a1, _} = start_op(s0, op)
    # Alice picks public sacrifice
    {:awaiting_input, :alice, p_a2, s_a2, _} =
      Engine.handle_action(s_a1, :alice, {:respond, p_a1.id, :sacrifice})

    sac_id = hd(p_a2.options.candidates)

    {:awaiting_input, :bob, p_b1, s_b1, _} =
      Engine.handle_action(s_a2, :alice, {:respond, p_a2.id, [sac_id]})

    # Bob sees Alice's public sacrifice
    {_proj_b, prompt_b, _ans_b, dec_b} = ask_client(s_b1, :bob)

    assert [%{player_id: :alice, choice: %{option: :sacrifice, objects: [^sac_id]}}] =
             prompt_b.options.earlier_choices

    assert hd(dec_b.prompt_requests).observation =~ "EARLIER PUBLIC CHOICES:\n  alice: sacrifice"

    # Bob picks private discard
    {:awaiting_input, :bob, p_b2, s_b2, _} =
      Engine.handle_action(s_b1, :bob, {:respond, p_b1.id, :discard})

    disc_id = hd(p_b2.options.hand)

    {:awaiting_input, :carol, _p_c1, s_c1, _} =
      Engine.handle_action(s_b2, :bob, {:respond, p_b2.id, [disc_id]})

    # Carol sees Alice's public sacrifice ONLY; Bob's private discard is redacted!
    {_proj_c, prompt_c, _ans_c, dec_c} = ask_client(s_c1, :carol)

    assert [%{player_id: :alice, choice: %{option: :sacrifice, objects: [^sac_id]}}] =
             prompt_c.options.earlier_choices

    obs_c = hd(dec_c.prompt_requests).observation
    assert obs_c =~ "EARLIER PUBLIC CHOICES:\n  alice: sacrifice"
    [_, earlier_block] = String.split(obs_c, "EARLIER PUBLIC CHOICES:\n", parts: 2)
    refute earlier_block =~ "bob:"
    refute obs_c =~ "BobSecretHand"
  end

  test "automatic (auto?: true) earlier answers are omitted from earlier_choices and prompt text" do
    # Give Alice only an artifact (neither :creature nor :land) so KeepPerType auto-answers %{} for Alice.
    art = card("Relic", [:artifact])
    bear_a = card("BearA", [:creature])
    bear_b = card("BearB", [:creature])
    land = card("Plains", [:land], subtypes: ["Plains"])

    {:ok, s0, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 7,
        players: %{
          alice: %{battlefield: [%{card_def: art}]},
          bob: %{battlefield: [%{card_def: bear_a}, %{card_def: bear_b}, %{card_def: land}]},
          carol: %{battlefield: [%{card_def: bear_a}, %{card_def: land}]}
        }
      })

    {:awaiting_input, :bob, _p_b, s_b, _} =
      VM.run(
        s0,
        {:choose_keep_per_type_and_sacrifice, :each_player, [:creature, :land]},
        %{controller_id: :alice}
      )

    {_proj_b, prompt_b, _ans_b, dec_b} = ask_client(s_b, :bob)
    assert prompt_b.options.earlier_choices == []
    refute Map.has_key?(prompt_b.options, :previous_choices)
    reqs_b = trace_requests(dec_b)
    assert reqs_b != []

    for pr <- reqs_b do
      refute pr.observation =~ "EARLIER PUBLIC CHOICES:"
    end
  end

  test "earlier player leaving (:concede) removes their choice from later players' earlier_choices and text" do
    s0 = three_player_state(:alice)

    {:awaiting_input, :alice, p_a, s_a, _} =
      start_op(s0, {:may, :each_player, {:change_life, :gain, :controller, 2}})

    {:awaiting_input, :bob, _p_b, s_b, _} =
      Engine.handle_action(s_a, :alice, {:respond, p_a.id, true})

    {_proj_b1, prompt_b1, _ans_b1, dec_b1} = ask_client(s_b, :bob)
    assert [%{player_id: :alice, choice: true}] = prompt_b1.options.earlier_choices
    assert hd(dec_b1.prompt_requests).observation =~ "EARLIER PUBLIC CHOICES:\n  alice: yes"

    # Alice concedes before Bob answers -> Bob is re-asked with Alice removed
    {:awaiting_input, :bob, _p_b2, s_b2, _} = Engine.handle_action(s_b, :alice, :concede)
    {_proj_b2, prompt_b2, _ans_b2, dec_b2} = ask_client(s_b2, :bob)
    assert prompt_b2.options.earlier_choices == []
    refute hd(dec_b2.prompt_requests).observation =~ "EARLIER PUBLIC CHOICES:"
  end

  test "Determinize pins public reveals and fails closed on one chooser privately looking across two libraries" do
    s0 = three_player_state(:alice)

    private_op =
      {:look_top_and_pick, :controller, 2, {:type, :creature},
       %{
         library_owner: :each_opponent,
         max: 1,
         up_to?: true,
         reveal_all?: false,
         destination: :hand,
         rest_destination: :graveyard
       }}

    {:awaiting_input, :alice, _p1, s_priv, _} = start_op(s0, private_op)
    assert {:error, :batched_private_choices} = Determinize.sample(s_priv, :alice, 1)

    public_op =
      {:look_top_and_pick, :controller, 2, {:type, :creature},
       %{
         library_owner: :each_opponent,
         max: 1,
         up_to?: true,
         reveal_all?: true,
         destination: :hand,
         rest_destination: :graveyard
       }}

    {:awaiting_input, :alice, p_pub1, s_pub1, _} = start_op(s0, public_op)
    bob_top = Enum.take(Zones.ids(s_pub1, {:library, :bob}), 2)
    carol_top = Enum.take(Zones.ids(s_pub1, {:library, :carol}), 2)

    {:ok, sampled1} = Determinize.sample(s_pub1, :alice, 17)
    assert Enum.take(Zones.ids(sampled1, {:library, :bob}), 2) == bob_top
    assert Enum.take(Zones.ids(sampled1, {:library, :carol}), 2) == carol_top

    {:awaiting_input, :alice, _p_pub2, s_pub2, _} =
      Engine.handle_action(s_pub1, :alice, {:respond, p_pub1.id, [hd(bob_top)]})

    {:ok, sampled2} = Determinize.sample(s_pub2, :alice, 17)
    assert Enum.take(Zones.ids(sampled2, {:library, :bob}), 2) == bob_top
    assert Enum.take(Zones.ids(sampled2, {:library, :carol}), 2) == carol_top

    {_proj2, prompt2, _ans2, dec2} = ask_client(s_pub2, :alice)
    assert [%{player_id: :alice, choice: [chosen_id]}] = prompt2.options.earlier_choices
    assert chosen_id == hd(bob_top)
    assert hd(dec2.prompt_requests).observation =~ "EARLIER PUBLIC CHOICES:\n  alice:"
  end

  @tag :tmp_dir
  test "real 2-seat Recorder + Replay round-trips multi-player {:may, :each_player, ...} with earlier_choices",
       %{tmp_dir: dir} do
    {:ok, zero} = ManaCost.parse("{0}")

    land = %CardDefinition{
      oracle_id: "ep-rec-land",
      name: "Plain Field",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Plains"],
      supported?: true
    }

    each_may_spells =
      for i <- 1..6 do
        %CardDefinition{
          oracle_id: "ep-rec-spell-#{i}",
          name: "Shared Boon #{i}",
          layout: "normal",
          types: [:sorcery],
          mana_value: 0,
          mana_cost: zero,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              effect: {:may, :each_player, {:mill, :controller, 1}}
            }
          ],
          supported?: true
        }
      end

    haste_finishers =
      for i <- 1..4 do
        %CardDefinition{
          oracle_id: "ep-rec-bear-#{i}",
          name: "Swift Striker #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero,
          power: 3,
          toughness: 2,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}],
          supported?: true
        }
      end

    store = CardStore.new([land | each_may_spells ++ haste_finishers])
    pool = Pool.from_supported(store)

    deck = %Deck{
      id: "ep-boon",
      name: "Shared Boon Deck",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [%{card: land.name, count: 20}] ++
          Enum.map(each_may_spells, &%{card: &1.name, count: 4}) ++
          Enum.map(haste_finishers, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    scorer = fn req ->
      {:ok,
       Map.new(req.questions, fn {qk, q} ->
         val =
           case q["type"] do
             "choice" ->
               c = q["criteria"]
               ks = c |> Map.keys() |> Enum.sort()

               pick =
                 Enum.find(ks, &(c[&1] =~ "Shared Boon")) ||
                   Enum.find(ks, &String.starts_with?(c[&1], "Cast")) ||
                   Enum.find(ks, &String.starts_with?(c[&1], "Attack")) ||
                   Enum.find(ks, &String.starts_with?(c[&1], "Do not block")) ||
                   hd(ks)

               %{"probabilities" => Map.new(ks, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}

             "noul" ->
               %{"noul" => if(req.kind == :confirm_may, do: 0.85, else: 0.95)}
           end

         {qk, val}
       end)}
    end

    {:ok, replay, _diag} =
      PremeAgents.record_with_diagnostics(
        deck,
        deck,
        id: "ep-may-2seat",
        matchup_id: "ep-boon",
        seed: 11,
        max_turns: 20,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts: [local_scorer: scorer, temperature: 0.0],
        seat2_client_opts: [local_scorer: scorer, temperature: 0.0],
        card_store: store,
        pool: pool
      )

    assert replay.result.outcome == "win"
    assert replay.result.seat_stats["seat1"].fallbacks == 0
    assert replay.result.seat_stats["seat2"].fallbacks == 0

    may_decs =
      for beat <- replay.beats,
          is_map(beat.decision),
          beat.decision.kind == :confirm_may,
          do: beat.decision

    assert length(may_decs) >= 2
    [first_may, second_may | _] = may_decs
    refute hd(first_may.prompt_requests).observation =~ "EARLIER PUBLIC CHOICES:"

    assert hd(second_may.prompt_requests).observation =~
             "EARLIER PUBLIC CHOICES:\n  #{first_may.player_id}: yes"

    path = Path.join(dir, "ep-may.json.gz")
    {:ok, _} = Replay.save!(replay, path)
    {:ok, loaded} = Replay.load(path)
    assert Map.delete(loaded, :file_size_bytes) == replay
  end

  test "choose_new_targets falls back cleanly instead of returning empty list, and stable_keywords sorts library top and prompt cards" do
    proj = %{
      viewer_id: "seat1",
      status: :in_progress,
      turn_number: 2,
      turn_order: ["seat1", "seat2"],
      active_player_id: "seat1",
      priority_player_id: nil,
      phase: :precombat_main,
      step: :precombat_main,
      combat: nil,
      battlefield: [],
      stack: [],
      exile: [],
      command: [],
      entering_battlefield: [],
      players: %{
        "seat1" => %{
          id: "seat1",
          name: "Seat 1",
          life: 20,
          counters: %{},
          mana_pool: %{},
          emblems: [],
          hand: [],
          graveyard: [],
          library: %{
            count: 5,
            top: %{object_id: 99, name: "Serra Angel", keywords: [:vigilance, :flying]}
          }
        },
        "seat2" => %{
          id: "seat2",
          name: "Seat 2",
          life: 20,
          counters: %{},
          mana_pool: %{},
          emblems: [],
          hand: %{count: 3},
          graveyard: [],
          library: %{count: 5}
        }
      },
      pending_prompt: %{
        id: 77,
        kind: :choose_new_targets,
        player_id: "seat1",
        message: "Choose new targets for the copy.",
        revealed_cards: [%{object_id: 101, name: "Vampire", keywords: [:lifelink, :flying]}],
        options: %{
          slots: [
            %{
              slot_id: :t1,
              current: [{:player, "seat2"}],
              legal_targets: [{:player, "seat1"}, {:player, "seat2"}],
              min: 1,
              max: 1
            }
          ],
          cards: [%{object_id: 102, name: "Knight", keywords: [:trample, :first_strike]}]
        }
      }
    }

    norm = DecisionClient.stable_keywords(proj)
    assert norm.players["seat1"].library.top.keywords == [:flying, :vigilance]
    assert hd(norm.pending_prompt.revealed_cards).keywords == [:flying, :lifelink]
    assert hd(norm.pending_prompt.options.cards).keywords == [:first_strike, :trample]

    ctx = deterministic_client_ctx()
    {ans, dec, _next_ctx} = DecisionClient.answer_prompt(proj, proj.pending_prompt, [], ctx)
    assert dec.fallback? == true
    assert ans == :keep
  end
end
