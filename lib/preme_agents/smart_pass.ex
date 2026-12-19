defmodule PremeAgents.SmartPass do
  @moduledoc """
  Shared priority auto-pass and forced-prompt pruning for `PremeAgents.Recorder` and live channels (adapted from `Preme.Playtest.Runner`).

  When `smart_pass?: true` and the stack is empty, automatically passes priority
  through quiet steps where holding a 0-mana activated ability (like `Putrid Leech`,
  `Atog`, or `Plagued Rusalka`) or an instant in hand would otherwise burn API
  calls on every phase transition:

    * `:upkeep`, `:draw`, `:beginning_of_combat`, `:combat_damage`, `:end_of_combat`
    * `:end_step` for the active player (the non-active player still receives
      full End Step priority for end-of-turn instants and card draw)
    * `:declare_attackers` / `:declare_blockers` when zero attackers were declared

  Whenever anything is on the stack, during Main 1 / Main 2, during active
  combat with attackers, or at the opponent's End Step, models always receive
  full priority.
  """

  alias PremeAgents.ActionDedup

  @quiet_empty_stack_steps [
    :upkeep,
    :draw,
    :beginning_of_combat,
    :combat_damage,
    :end_of_combat
  ]

  @doc """
  Returns `true` if `pid` should automatically pass priority on `proj` given
  their filtered `legal` actions.
  """
  @spec auto_pass?(map(), String.t(), [term()], boolean()) :: boolean()
  def auto_pass?(proj, pid, legal, smart_pass? \\ true)
      when is_map(proj) and is_binary(pid) and is_list(legal) do
    pruned = ActionDedup.prune_redundant_actions(legal, proj)
    only_pass?(pruned) or (smart_pass? and smart_pass_step?(proj, pid, pruned))
  end

  @doc """
  Returns `{:ok, answer}` for forced single-choice prompts that carry no real
  decision, or `:none` when the model should decide.
  """
  @spec trivial_prompt_answer(map()) :: {:ok, term()} | :none
  def trivial_prompt_answer(%{
        kind: :choose_targets,
        options: %{legal_targets: [only], min_targets: 1, max_targets: 1}
      }),
      do: {:ok, [only]}

  def trivial_prompt_answer(%{
        kind: :choose_modes,
        options: %{legal_modes: legal, min: m, max: m}
      })
      when is_list(legal) and length(legal) == m,
      do: {:ok, legal}

  def trivial_prompt_answer(%{
        kind: :order_triggers,
        options: %{trigger_ids: [only]}
      }),
      do: {:ok, [only]}

  def trivial_prompt_answer(%{
        kind: :choose_replacement,
        options: %{candidates: [%{id: id}]}
      }),
      do: {:ok, id}

  def trivial_prompt_answer(%{
        kind: :choose_mana,
        options: %{allowed: [only], any_combination?: true, amount: n}
      })
      when is_integer(n) and n > 0,
      do: {:ok, List.duplicate(only, n)}

  def trivial_prompt_answer(%{
        kind: :choose_mana,
        options: %{allowed: [only]}
      }),
      do: {:ok, only}

  def trivial_prompt_answer(%{
        kind: :order_graveyard_cards,
        options: %{cards: cards}
      })
      when is_list(cards),
      do: {:ok, Enum.map(cards, &card_id/1)}

  def trivial_prompt_answer(%{
        kind: :order_library_cards,
        options: %{cards: cards, destination: :bottom_any_order}
      })
      when is_list(cards),
      do: {:ok, Enum.map(cards, &card_id/1)}

  def trivial_prompt_answer(%{
        kind: :order_library_cards,
        options: %{cards: cards}
      })
      when is_list(cards) and length(cards) <= 1,
      do: {:ok, Enum.map(cards, &card_id/1)}

  def trivial_prompt_answer(_prompt), do: :none

  defp card_id(%{object_id: oid}), do: oid
  defp card_id(oid), do: oid

  defp only_pass?(legal) do
    :pass_priority in legal and
      Enum.all?(legal, fn
        :pass_priority -> true
        :concede -> true
        {:activate_mana_ability, _, _} -> true
        _ -> false
      end)
  end

  defp smart_pass_step?(proj, pid, legal) do
    stack_empty? = Map.get(proj, :stack, []) == []
    step = Map.get(proj, :step)

    stack_empty? and :pass_priority in legal and
      (step in @quiet_empty_stack_steps or
         (step == :end_step and Map.get(proj, :active_player_id) == pid) or
         (step in [:declare_attackers, :declare_blockers] and
            no_attackers?(Map.get(proj, :combat))))
  end

  defp no_attackers?(nil), do: true
  defp no_attackers?(%{attackers: []}), do: true
  defp no_attackers?(%{attackers: nil}), do: true
  defp no_attackers?(_), do: false
end
