defmodule PremeAgents.BlockOfferTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, CardStore, Combat, CombatState, Projection}
  alias PremeAgents.CoordinatedDecision

  test "every offered completion is accepted by the engine" do
    for {keyword, seed} <-
          Enum.with_index(
            [:forestwalk, :skulk, :horsemanship, :menace, {:protection, {:type, :creature}}],
            1
          ) do
      s = position(keyword, seed, 2)
      p = Projection.describe_prompt(s, :bob)
      %{choice_spec: {:combat_assign, o}} = p

      plans =
        case CoordinatedDecision.plan_blockers(
               Projection.for_player(s, :bob),
               o.candidates,
               o.attackers,
               offer: o
             ) do
          {:auto, m} -> [m]
          {:joint, items} -> Enum.map(items, &elem(&1, 0))
        end

      assert length(plans) == if(keyword == :menace, do: 2, else: 1)

      for plan <- plans do
        assert {:ok, _, _} = Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, plan}, [])
      end
    end
  end

  test "sequential menace choices respect skipped blockers and force the last legal completion" do
    s = position(:menace, 6, 5)
    p = Projection.describe_prompt(s, :bob)
    {:combat_assign, offer} = p.choice_spec
    [_, _, _, fourth, last] = offer.candidates

    scorer = fn req ->
      [{key, q}] = Map.to_list(req.questions)
      skip = key != "blk_#{fourth}"

      {choice, _} =
        Enum.find(q["criteria"], fn {_, label} -> String.starts_with?(label, "Do not") == skip end) ||
          hd(Map.to_list(q["criteria"]))

      probs = Map.new(q["criteria"], fn {k, _} -> {k, if(k == choice, do: 1.0, else: 0.0)} end)
      {:ok, %{key => %{"probabilities" => probs}}}
    end

    ctx = PremeAgents.DecisionClient.new_ctx(backend: :local, local_scorer: scorer)

    {plan, trace, _} =
      PremeAgents.DecisionClient.answer_prompt(Projection.for_player(s, :bob), p, [], ctx)

    assert Map.keys(plan) |> Enum.sort() == Enum.sort([fourth, last])
    assert length(List.last(trace.sub_decisions).options) == 1
    assert Enum.all?(trace.sub_decisions, &String.starts_with?(&1.question_key, "blk_"))
    assert {:ok, _, _} = Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, plan}, [])
  end

  test "sequential blockers keep answered steps and prompts when a later blocker fails" do
    s = position(:menace, 7, 5)
    p = Projection.describe_prompt(s, :bob)
    {:combat_assign, offer} = p.choice_spec
    [first, second | _] = offer.candidates
    counter = :atomics.new(1, [])

    scorer = fn req ->
      idx = :atomics.add_get(counter, 1, 1) - 1

      if idx == 1 do
        {:ok, %{}}
      else
        [{key, q}] = Map.to_list(req.questions)
        ks = Map.keys(q["criteria"]) |> Enum.sort()
        probs = Map.new(ks, &{&1, Float.round(1.0 / length(ks), 4)})
        {:ok, %{key => %{"choice" => hd(ks), "probabilities" => probs}}}
      end
    end

    ctx = PremeAgents.DecisionClient.new_ctx(backend: :local, local_scorer: scorer)

    {plan, trace, next_ctx} =
      PremeAgents.DecisionClient.answer_prompt(Projection.for_player(s, :bob), p, [], ctx)

    assert trace.fallback? == true
    assert trace.fallback_reason =~ "blk_#{second}"
    assert next_ctx.stats.fallbacks == 1
    assert length(trace.prompt_requests) == 2

    assert Enum.map(trace.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "blk_#{first}",
             "blk_#{second}"
           ]

    assert Enum.map(trace.sub_decisions, & &1.question_key) == ["blk_#{first}", "blk_#{second}"]
    assert Enum.map(trace.sub_decisions, & &1.fallback?) == [false, true]
    assert map_size(hd(trace.sub_decisions).choice_probabilities) > 0
    assert {:ok, _, _} = Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, plan}, [])
  end

  test "heuristic and fallback block plans are repaired against the combat offer" do
    for {keyword, seed} <-
          Enum.with_index(
            [:forestwalk, :horsemanship, :menace, {:protection, {:type, :creature}}],
            10
          ) do
      s = position(keyword, seed, 2)
      proj = Projection.for_player(s, :bob)
      p = Projection.describe_prompt(s, :bob)

      # Verify raw Heuristic produces an illegal block plan that requires repair.
      {raw_plan, _} = Preme.Playtest.Policy.Heuristic.answer_prompt(proj, p, [], %{})

      assert {:error, _} =
               Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, raw_plan}, [])

      heur_ctx = PremeAgents.DecisionClient.new_ctx(backend: :heuristic)

      {repaired_plan, _trace, _ctx} =
        PremeAgents.DecisionClient.answer_prompt(proj, p, [], heur_ctx)

      assert {:ok, _, _} =
               Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, repaired_plan}, [])
    end

    # Also verify repair runs when a local/provider scorer fails on a joint block prompt.
    s = position(:menace, 20, 2)
    proj = Projection.for_player(s, :bob)
    p = Projection.describe_prompt(s, :bob)

    failing_ctx =
      PremeAgents.DecisionClient.new_ctx(
        backend: :local,
        local_scorer: fn _ -> {:error, :scorer_failed} end
      )

    {fallback_plan, trace, next_ctx} =
      PremeAgents.DecisionClient.answer_prompt(proj, p, [], failing_ctx)

    assert trace.fallback? == true
    assert next_ctx.stats.fallbacks == 1
    assert {:ok, _, _} = Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, fallback_plan}, [])
  end

  defp position(keyword, seed, count) do
    card = fn name, attrs ->
      struct!(
        CardDefinition,
        [oracle_id: name, name: name, layout: "normal", supported?: true] ++ attrs
      )
    end

    a =
      card.("Attacker",
        types: [:creature],
        power: 1,
        toughness: 2,
        abilities: [%{kind: :keyword, keywords: [keyword], id: {:line, 1}, line: 1}]
      )

    b = card.("Blocker", types: [:creature], power: 3, toughness: 2)
    land = card.("Forest", types: [:land], subtypes: ["Forest"])
    seat = fn bf -> %{"battlefield" => bf, "library" => ["Forest"], "filler" => 0} end

    {:ok, s, _} =
      Preme.Oracle.Setup.build(
        %{
          "seed" => seed,
          "setup" => %{
            "alice" => seat.(["Attacker"]),
            "bob" => seat.(["Forest" | List.duplicate("Blocker", count)])
          }
        },
        CardStore.new([a, b, land])
      )

    id =
      Enum.find(Projection.for_player(s, :alice).battlefield, &(&1.name == "Attacker")).object_id

    combat = %CombatState{
      attacker_defenders: %{id => :bob},
      attackers: %{id => {:player, :bob}},
      attackers_declared?: true
    }

    {:awaiting_input, :bob, _p, s, _} =
      Combat.enter_declare_blockers(
        %{s | combat: combat, phase: :combat, step: :declare_blockers},
        []
      )

    s
  end
end
