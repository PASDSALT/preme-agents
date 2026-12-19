defmodule PremeAgents.Decks.Deck do
  @moduledoc """
  A deck loaded from a local list or constructed in memory.
  """

  @enforce_keys [:id, :name, :by, :credit, :cards, :total_cards]
  defstruct [
    :id,
    :name,
    :by,
    :credit,
    :source,
    :cards,
    :total_cards,
    category: :preset,
    era: nil,
    event: nil,
    adaptations: []
  ]

  @type card_entry :: %{card: String.t(), count: pos_integer()}
  @type category :: :preset | :classic | :custom

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          by: String.t(),
          credit: String.t(),
          source: String.t() | nil,
          cards: [card_entry()],
          total_cards: non_neg_integer(),
          category: category(),
          era: String.t() | nil,
          event: String.t() | nil,
          adaptations: [String.t()]
        }
end
