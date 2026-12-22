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
    assert {:ok, _, _} = Preme.Playtest.Attempt.run(s, :bob, {:respond, p.id, plan}, [])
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
