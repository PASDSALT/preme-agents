defmodule PremeAgents.OptionalPaymentRecordingTest do
  use ExUnit.Case, async: true

  test "paying life for an untapped land records a direct answer without an automatic mana retry" do
    {a, b, setup} = PremeAgents.Demo.setup()

    replacement = %{
      id: {:line, 1},
      line: 1,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: {:optional, {:pay_life, 2}, [], [:tapped]}
    }

    cards =
      for {id, c} <- setup[:card_store].by_oracle_id do
        if id == "demo-land", do: %{c | abilities: [replacement]}, else: c
      end

    store = Preme.CardStore.new(cards)

    override = fn
      :prompt, _, %{kind: :pay_optional_cost}, _ -> true
      _, _, _, answer -> answer
    end

    {:ok, replay, d} =
      PremeAgents.record_with_diagnostics(a, b,
        seed: 43,
        max_turns: 3,
        card_store: store,
        pool: Preme.Deck.Pool.from_supported(store),
        decision_override: override
      )

    payments = Enum.filter(d.attempts, &(&1.prompt_kind == :pay_optional_cost))
    assert payments != []

    for p <- payments do
      assert p.source == :policy
      assert {:respond, _, true} = p.action
      assert p.outcome == :ok
      beat = Enum.find(replay.beats, &(&1.decision && &1.decision.id == p.decision_ref))
      assert beat.decision.applied_action == p.action
      refute beat.decision.substituted?
      events = Enum.map(beat.event_log, & &1.event)
      history = PremeAgents.ModelContext.format_view(beat.projection, %{}, events)
      assert history =~ "#{p.player_id} lost 2 life"
    end
  end
end
