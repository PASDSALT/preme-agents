defmodule PremeAgents do
  @moduledoc """
  Run two-player PREME games without a web application.

      {a, b, opts} = PremeAgents.Demo.setup()
      {:ok, result} = PremeAgents.play(a, b, [seed: 42] ++ opts)

  Use `load/3` with a locally prepared PREME checkout and two deck files
  for real cards. Set `:seat1_backend` and `:seat2_backend` to `:heuristic`,
  `:jev` or `:gemini`. Hosted providers receive player observations.
  """

  alias PremeAgents.{Decks, Recorder}

  def load(root, path1, path2) do
    with {:ok, store} <- Preme.CardLoader.load_default(Path.expand(root)),
         pool = Preme.Deck.Pool.from_supported(store),
         {:ok, a} <- Decks.resolve_file(path1, pool),
         {:ok, b} <- Decks.resolve_file(path2, pool) do
      {:ok, {a, b, [card_store: store, pool: pool]}}
    end
  end

  @doc "Play a match without retaining replay frames."
  defdelegate play(deck1, deck2, opts), to: Recorder

  @doc "Return the complete PREME TV replay, including both hands and decision traces."
  defdelegate record(deck1, deck2, opts), to: Recorder

  @doc "Return `{:ok, replay, diagnostics}` including Reproducer v4 attempts, findings, and store digest."
  defdelegate record_with_diagnostics(deck1, deck2, opts), to: Recorder
end
