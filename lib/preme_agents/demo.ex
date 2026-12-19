defmodule PremeAgents.Demo do
  @moduledoc """
  Two synthetic 60-card decks for local games without a downloaded card store.
  """
  alias Preme.{CardDefinition, CardStore}
  alias Preme.Deck.Pool
  alias PremeAgents.Decks.Deck

  def setup do
    land = %CardDefinition{
      oracle_id: "demo-land",
      name: "Tidal Shelf",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Island"],
      supported?: true
    }

    fast = creatures("Kite", 2, 1)
    sturdy = creatures("Tern", 1, 2)
    store = CardStore.new([land | fast ++ sturdy])

    {deck("kites", land, fast), deck("terns", land, sturdy),
     [card_store: store, pool: Pool.from_supported(store)]}
  end

  defp creatures(prefix, power, toughness) do
    {:ok, cost} = Preme.ManaCost.parse("{1}")

    for i <- 1..9 do
      %CardDefinition{
        oracle_id: "demo-#{prefix}-#{i}",
        name: "Trial #{prefix} #{i}",
        layout: "normal",
        types: [:creature],
        mana_value: 1,
        mana_cost: cost,
        power: power,
        toughness: toughness,
        supported?: true
      }
    end
  end

  defp deck(id, land, creatures) do
    cards = [%{card: land.name, count: 24} | Enum.map(creatures, &%{card: &1.name, count: 4})]

    %Deck{
      id: id,
      name: String.capitalize(id),
      by: "PREME Agents",
      credit: "Synthetic sample",
      category: :custom,
      cards: cards,
      total_cards: 60
    }
  end
end
