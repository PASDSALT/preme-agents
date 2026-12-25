defmodule PremeAgents.D3RecordingFieldsTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, ManaCost}
  alias Preme.Deck.Pool
  alias PremeAgents.{DecisionClient, Demo, PremeCompat, Provenance, Replay}
  alias PremeAgents.Decks.Deck

  test "PremeCompat.check/0 passes on required PREME P13 revision" do
    assert :ok = PremeCompat.check()
    assert :ok = PremeCompat.check!()
  end

  @tag :tmp_dir
  test "Provenance stamps replay and diagnostics and survives Replay roundtrip", %{tmp_dir: dir} do
    stamp = Provenance.current()

    assert {stamp.preme_rev, stamp.preme_dirty?} ==
             Provenance.git_state(Provenance.checkout_dir(Preme, "PREME_PATH"))

    assert {stamp.preme_agents_rev, stamp.preme_agents_dirty?} ==
             Provenance.git_state(Provenance.checkout_dir(PremeAgents, "PREME_AGENTS_PATH"))

    assert is_binary(stamp.preme_rev) and byte_size(stamp.preme_rev) == 40
    assert is_boolean(stamp.preme_dirty?)
    assert is_binary(stamp.preme_agents_rev) and byte_size(stamp.preme_agents_rev) == 40
    assert is_boolean(stamp.preme_agents_dirty?)

    {a, b, setup} = Demo.setup()

    {:ok, replay, diag} =
      PremeAgents.record_with_diagnostics(a, b, [seed: 43, max_turns: 2] ++ setup)

    assert replay.unrecorded_options == []
    stamp = Map.put(stamp, :build_check, :fixture)
    assert replay.provenance == stamp
    assert diag.provenance == stamp

    path = Path.join(dir, "prov.json.gz")
    {:ok, _} = Replay.save!(replay, path)
    {:ok, loaded} = Replay.load(path)
    assert loaded.provenance == stamp
  end

  test "ask_noul records yes_answer and yes_prob directly for both true and false" do
    proj = %{
      viewer_id: "seat1",
      active_player_id: "seat1",
      priority_player_id: "seat1",
      turn_order: ["seat1", "seat2"],
      turn_number: 1,
      phase: :precombat_main,
      step: :main,
      players: %{
        "seat1" => %{
          life: 20,
          hand: [],
          graveyard: [],
          library: %{count: 50},
          mana_pool: %{},
          counters: %{},
          emblems: [],
          lost?: false
        },
        "seat2" => %{
          life: 20,
          hand: %{count: 7},
          graveyard: [],
          library: %{count: 50},
          mana_pool: %{},
          counters: %{},
          emblems: [],
          lost?: false
        }
      },
      battlefield: [],
      stack: [],
      exile: [],
      combat: nil
    }

    prompt = %{
      id: 1,
      kind: :confirm_may,
      message: "You may sacrifice a creature",
      options: %{description: "sacrifice a creature"}
    }

    for {p_val, expected_bool} <- [{0.82, true}, {0.17, false}] do
      scorer = fn req ->
        [{qk, %{"type" => "noul"}}] = Map.to_list(req.questions)
        {:ok, %{qk => %{"noul" => p_val}}}
      end

      ctx = DecisionClient.new_ctx(backend: :local, local_scorer: scorer, tactical_hints?: false)
      {ans, trace, _ctx2} = DecisionClient.answer_prompt(proj, prompt, [], ctx)
      assert ans == expected_bool
      assert trace.metric == :yes_no
      assert trace.yes_answer == expected_bool
      assert_in_delta trace.yes_prob, p_val, 1.0e-6
    end
  end

  test "sequential declare_attackers and declare_blockers align req.kind with trace.kind and populate sub_decisions" do
    # 5 distinct creatures -> 2^5 = 32 > max_joint_plans -> forces sequential attackers and blockers
    {:ok, zero_cost} = ManaCost.parse("{0}")

    creatures =
      for i <- 1..10 do
        %CardDefinition{
          oracle_id: "seq-cr-#{i}",
          name: "Seq Beast #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero_cost,
          power: 1 + rem(i, 4),
          toughness: 3 + rem(i, 5),
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}],
          supported?: true
        }
      end

    land = %CardDefinition{
      oracle_id: "seq-land",
      name: "Seq Plains",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Plains"],
      supported?: true
    }

    store = CardStore.new([land | creatures])
    pool = Pool.from_supported(store)

    deck = %Deck{
      id: "seq-deck",
      name: "Seq Deck",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [%{card: land.name, count: 20}] ++
          Enum.map(creatures, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    parent = self()

    scorer = fn req ->
      send(parent, {:req_seen, req.kind, req.questions, is_list(req.items)})

      answers =
        Map.new(req.questions, fn {qk, q} ->
          ans =
            case q["type"] do
              "choice" ->
                crit = q["criteria"]
                keys = crit |> Map.keys() |> Enum.sort()

                pick =
                  Enum.find(keys, &String.starts_with?(crit[&1], "Play first")) ||
                    Enum.find(keys, &String.starts_with?(crit[&1], "Cast")) ||
                    Enum.find(keys, &String.starts_with?(crit[&1], "Attack")) ||
                    Enum.find(keys, &String.starts_with?(crit[&1], "Block")) ||
                    hd(keys)

                %{"probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}

              "noul" ->
                %{"noul" => 1.0}

              "score" ->
                %{"score" => 3.0}
            end

          {qk, ans}
        end)

      {:ok, answers}
    end

    {:ok, replay, _diag} =
      PremeAgents.record_with_diagnostics(
        deck,
        deck,
        seed: 7,
        max_turns: 4,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts: [local_scorer: scorer],
        seat2_client_opts: [local_scorer: scorer]
      )

    seen_reqs = drain_reqs([])

    seq_atk_traces =
      for b <- replay.beats,
          d = b.decision,
          is_map(d),
          d.kind == :attackers,
          d.sub_decisions != [],
          do: d

    seq_blk_traces =
      for b <- replay.beats,
          d = b.decision,
          is_map(d),
          d.kind == :blockers,
          d.sub_decisions != [],
          do: d

    assert seq_atk_traces != [], "expected sequential attacker decision with 5 distinct creatures"
    assert seq_blk_traces != [], "expected sequential blocker decision with 5 distinct creatures"

    for d <- seq_atk_traces ++ seq_blk_traces do
      assert length(d.sub_decisions) == length(d.prompt_requests)

      for sub <- d.sub_decisions do
        assert sub.kind == d.kind
        assert sub.metric == :probability
        assert is_binary(sub.chosen_key)
        assert is_map(sub.choice_probabilities)
      end
    end

    # Every sequential atk_* and blk_* request seen by local_scorer had kind == :attackers / :blockers
    atk_reqs =
      Enum.filter(seen_reqs, fn {_kind, qs, _items?} ->
        Enum.any?(Map.keys(qs), &String.starts_with?(&1, "atk_"))
      end)

    blk_reqs =
      Enum.filter(seen_reqs, fn {_kind, qs, _items?} ->
        Enum.any?(Map.keys(qs), &String.starts_with?(&1, "blk_"))
      end)

    assert atk_reqs != []
    assert blk_reqs != []
    assert Enum.all?(atk_reqs, fn {kind, _qs, items?} -> kind == :attackers and items? end)
    assert Enum.all?(blk_reqs, fn {kind, _qs, items?} -> kind == :blockers and items? end)
  end

  defp drain_reqs(acc) do
    receive do
      {:req_seen, kind, qs, items?} -> drain_reqs([{kind, qs, items?} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @tag :tmp_dir
  test "git states track distinct commits and uncommitted files", %{tmp_dir: dir} do
    revisions =
      for name <- ["engine", "agents"] do
        root = Path.join(dir, name)
        File.mkdir!(root)

        git = fn args ->
          {out, 0} = System.cmd("git", ["-C", root | args])
          String.trim(out)
        end

        git.(["init", "-q", "-b", "main"])

        git.([
          "-c",
          "user.name=test",
          "-c",
          "user.email=test@example.org",
          "commit",
          "--allow-empty",
          "-m",
          name
        ])

        rev = git.(["rev-parse", "HEAD"])
        assert {^rev, false} = Provenance.git_state(root)
        File.write!(Path.join(root, "dirty"), "x")
        assert {^rev, true} = Provenance.git_state(root)
        rev
      end

    assert length(Enum.uniq(revisions)) == 2
  end

  test "permanent abilities do not hide the cast" do
    for {name, text} <- [
          {"Kami of Ancient Law", "Destroy target enchantment."},
          {"Plagued Rusalka", "Target creature gets -1/-1."},
          {"Tin Street Hooligan", "Destroy target artifact."},
          {"Mystic Snake", "Counter target spell."},
          {"Mesmeric Fiend", "Target opponent reveals their hand. Exile a card."}
        ] do
      obj = %{
        object_id: 1,
        name: name,
        owner_id: :a,
        types: [:creature],
        abilities: [%{text: text}]
      }

      proj = %{
        battlefield: [],
        command: [],
        stack: [],
        exile: [],
        turn_order: [:a, :b],
        players: %{a: %{hand: [obj], graveyard: []}, b: %{hand: [], graveyard: []}}
      }

      assert [{:cast_spell, 1}] ==
               PremeAgents.ActionDedup.prune_redundant_actions([{:cast_spell, 1}], proj)
    end
  end

  test "combat and hand labels are stable across keyword set enumeration orders" do
    for kws <- [[:lifelink, :prowess], [:prowess, :lifelink]] do
      obj = %{name: "Seeker of the Way", keywords: kws, power: 4, toughness: 4, object_id: 1}

      proj =
        DecisionClient.stable_keywords(%{
          battlefield: [obj],
          players: %{a: %{hand: [obj]}, b: %{hand: %{count: 4}}}
        })

      assert hd(proj.battlefield).keywords == [:lifelink, :prowess]
      assert proj.players.a.hand == proj.battlefield
      assert proj.players.b.hand == %{count: 4}
    end
  end

  test "unsupported seat options retain their names without storing private values" do
    {a, b, setup} = Demo.setup()

    {:ok, replay} =
      PremeAgents.record(
        a,
        b,
        [
          seed: 7,
          max_turns: 1,
          seat2_client_opts: [deck_strategy: "custom", seed: 9, tactical_hints?: false]
        ] ++ setup
      )

    assert replay.unrecorded_options == [
             {"seat2", :deck_strategy},
             {"seat2", :seed},
             {"seat2", :tactical_hints?}
           ]
  end

  test "priority and prompt object labels do not depend on keyword enumeration" do
    {_, _, setup} = Demo.setup()
    {:ok, card} = CardStore.fetch_by_name(setup[:card_store], "Trial Kite 1")
    {:ok, land} = CardStore.fetch_by_name(setup[:card_store], "Tidal Shelf")

    {:ok, state, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:a, :b],
        players: %{a: %{battlefield: [%{card_def: card}], hand: [%{card_def: land}]}, b: %{}},
        seed: 5
      })

    proj = Preme.Projection.for_player(state, :a)

    ask = fn keywords ->
      view = Map.update!(proj, :battlefield, fn [obj] -> [%{obj | keywords: keywords}] end)

      ctx =
        DecisionClient.new_ctx(
          backend: :local,
          local_scorer: fn req ->
            obj = hd(req.proj.battlefield)

            text =
              if req.kind == :attackers do
                inspect(req.questions)
              else
                Preme.Playtest.StateFormatter.short_obj_label(obj, obj.object_id)
              end

            send(self(), {:text, text})

            {:ok,
             Map.new(req.questions, fn {k, q} ->
               {k,
                if(q["type"] == "noul",
                  do: %{"noul" => 0.9},
                  else: %{"probabilities" => Map.new(Map.keys(q["criteria"]), &{&1, 0.5})}
                )}
             end)}
          end
        )

      DecisionClient.choose_action(view, Preme.Engine.legal_actions(state, :a), [], ctx)
      assert_received {:text, priority}

      DecisionClient.answer_prompt(
        view,
        %{
          id: 1,
          kind: :declare_attackers,
          options: %{candidates: [hd(view.battlefield).object_id], valid_targets: [{:player, :b}]}
        },
        [],
        ctx
      )

      assert_received {:text, prompt}
      {priority, prompt}
    end

    expected = ask.([:flying, :lifelink])
    assert expected == ask.([:lifelink, :flying])
    assert elem(expected, 1) =~ ~r/flying.*lifelink/i
  end
end
