defmodule PremeAgents.KnownHandExitTest do
  use ExUnit.Case, async: true
  alias Preme.{EventPipeline, Events, Projection, Zones}
  alias PremeAgents.{Decks, Demo, ModelContext}

  test "an anonymous hand departure weakens certainty for either viewer" do
    {a, b, setup} = Demo.setup()

    decks =
      Map.new([a: a, b: b], fn {pid, d} -> {pid, Decks.expand_for_engine(d, setup[:pool])} end)

    {:awaiting_input, _, _, initial, _} =
      Preme.Playtest.Attempt.new_game(setup[:card_store], decks, [:a, :b], 1)

    for {owner, viewer} <- [a: :b, b: :a] do
      id = hd(Zones.ids(initial, {:library, owner}))

      {field, [move]} =
        EventPipeline.apply_event(initial, %Events.MoveZone{object_id: id, to: :battlefield})

      {hand, [bounce] = events} =
        EventPipeline.apply_event(field, %Events.MoveZone{
          object_id: move.new_object_id,
          to: {:hand, owner}
        })

      filtered = Projection.filter_events(events, field, hand, viewer)
      assert [name] = ModelContext.update_known_opp_hand([], filtered, viewer)
      oid = bounce.new_object_id

      shown = %Events.CardsShown{
        entity_ids: [hand.objects[oid].entity_id],
        viewers: [viewer],
        reason: :reveal
      }

      {shown_state, events} = EventPipeline.apply_event(hand, shown)

      assert [%{cards: [%{name: ^name, object_id: nil}]}] =
               Projection.filter_events(events, hand, shown_state, viewer)

      {shuffled, events} =
        EventPipeline.apply_event(hand, %Events.ShuffleLibrary{player_id: owner})

      assert [^name] =
               ModelContext.update_known_opp_hand(
                 [name],
                 Projection.filter_events(events, hand, shuffled, viewer),
                 viewer
               )

      {next, events} =
        EventPipeline.apply_event(hand, %Events.MoveZone{object_id: oid, to: {:library, owner}})

      hidden = Projection.filter_events(events, hand, next, viewer)
      assert [%{card: nil, from: {:hand, ^owner}}] = hidden
      assert [] == ModelContext.update_known_opp_hand([name], hidden, viewer)
      assert [name] == ModelContext.update_known_opp_hand([name, name, "Other"], hidden, viewer)

      {discarded, events} =
        EventPipeline.apply_event(hand, %Events.DiscardCard{object_id: oid, player_id: owner})

      assert [name, "Other"] ==
               ModelContext.update_known_opp_hand(
                 [name, name, "Other"],
                 Projection.filter_events(events, hand, discarded, viewer),
                 viewer
               )
    end
  end
end
