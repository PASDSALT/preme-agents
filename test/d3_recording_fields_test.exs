defmodule PremeAgents.D3RecordingFieldsTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, ManaCost}
  alias Preme.Deck.Pool
  alias PremeAgents.{DecisionClient, Demo, PremeCompat, Provenance, Replay}
  alias PremeAgents.Decks.Deck

  test "PremeCompat.check/0 passes on preme 62ccc6f" do
    assert :ok = PremeCompat.check()
    assert :ok = PremeCompat.check!()
  end

  @tag :tmp_dir
  test "Provenance stamps replay and diagnostics and survives Replay roundtrip", %{tmp_dir: dir} do
    stamp = Provenance.current()
    assert is_binary(stamp.preme_rev) and byte_size(stamp.preme_rev) == 40
    assert is_boolean(stamp.preme_dirty?)
    assert is_binary(stamp.preme_agents_rev) and byte_size(stamp.preme_agents_rev) == 40
    assert is_boolean(stamp.preme_agents_dirty?)

    {a, b, setup} = Demo.setup()

    {:ok, replay, diag} =
      PremeAgents.record_with_diagnostics(a, b, [seed: 43, max_turns: 2] ++ setup)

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
end
