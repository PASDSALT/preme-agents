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

  alias Preme.Playtest.StateFormatter
  alias Preme.Prompt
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

  def auto_pass?(%{broadcast?: true}, _pid, _legal, _smart_pass?) do
    raise ArgumentError,
          "SmartPass.auto_pass?/4 requires a player-scoped projection, got a broadcast projection (broadcast?: true)"
  end

  def auto_pass?(proj, pid, legal, smart_pass?)
      when is_map(proj) and is_binary(pid) and is_list(legal) do
    pruned = ActionDedup.prune_redundant_actions(legal, proj)
    only_pass?(pruned) or (smart_pass? and smart_pass_step?(proj, pid, pruned))
  end

  @doc """
  Returns `{:ok, answer}` when `prompt` has a single engine-forced legal
  response, or `:none` when the answering player still has a real choice.

  Prefers an attached `:trivial_answer` from `Preme.Projection.describe_prompt/2`
  (strictly respecting an explicit `:none`), and otherwise delegates to
  `Preme.Prompt.Choices.trivial_answer/1`. Never applies driver-only strategic
  shortcuts.
  """
  @spec forced_prompt_answer(map()) :: {:ok, term()} | :none
  def forced_prompt_answer(%{trivial_answer: {:ok, ans}}), do: {:ok, ans}
  def forced_prompt_answer(%{trivial_answer: :none}), do: :none

  def forced_prompt_answer(prompt) when is_map(prompt) do
    Prompt.Choices.trivial_answer(prompt)
  end

  def forced_prompt_answer(_prompt), do: :none

  @doc """
  Returns `{:ok, answer}` for driver-level strategic shortcuts (commuting or
  identical simultaneous triggers, graveyard ordering, bottom-of-library
  ordering, or single/one-each target divisions), strictly separate from
  engine-forced answers.
  """
  @spec strategic_shortcut_answer(map()) :: {:ok, term()} | :none
  def strategic_shortcut_answer(%{
        kind: :order_triggers,
        options: %{trigger_ids: ids, triggers: triggers}
      })
      when is_list(ids) and is_list(triggers) and length(ids) >= 2 do
    sigs =
      Enum.map(triggers, fn t ->
        {Map.get(t, :source_name), Map.get(t, :text), Map.get(t, :modes)}
      end)

    if length(Enum.uniq(sigs)) <= 1 or Enum.all?(triggers, &purely_commuting_trigger?/1),
      do: {:ok, ids},
      else: :none
  end

  def strategic_shortcut_answer(%{
        kind: :order_graveyard_cards,
        options: %{cards: cards}
      })
      when is_list(cards),
      do: {:ok, Enum.map(cards, &card_id/1)}

  def strategic_shortcut_answer(%{
        kind: :order_library_cards,
        options: %{cards: cards, destination: :bottom_any_order}
      })
      when is_list(cards),
      do: {:ok, Enum.map(cards, &card_id/1)}

  def strategic_shortcut_answer(%{
        kind: :order_library_cards,
        options: %{cards: cards}
      })
      when is_list(cards) and length(cards) <= 1,
      do: {:ok, Enum.map(cards, &card_id/1)}

  def strategic_shortcut_answer(%{
        kind: :divide_among_targets,
        options: %{targets: [only], total: total}
      })
      when is_integer(total) and total >= 1,
      do: {:ok, %{only => total}}

  def strategic_shortcut_answer(%{
        kind: :divide_among_targets,
        options: %{targets: targets, total: total}
      })
      when is_list(targets) and is_integer(total) and length(targets) == total and total >= 1,
      do: {:ok, Map.new(targets, &{&1, 1})}

  def strategic_shortcut_answer(_prompt), do: :none

  @doc """
  Returns `{:ok, answer}` for forced single-choice prompts (via
  `forced_prompt_answer/1`) or, when `:shortcuts?` is `true` and `prompt` does
  not carry an explicit `trivial_answer: :none`, driver-level strategic
  shortcuts (via `strategic_shortcut_answer/1`).
  """
  @spec trivial_prompt_answer(map(), keyword()) :: {:ok, term()} | :none
  def trivial_prompt_answer(prompt, opts \\ []) when is_list(opts) do
    case forced_prompt_answer(prompt) do
      {:ok, _} = forced ->
        forced

      :none ->
        if Keyword.get(opts, :shortcuts?, true) and
             not (is_map(prompt) and Map.get(prompt, :trivial_answer) == :none) do
          strategic_shortcut_answer(prompt)
        else
          :none
        end
    end
  end

  defp purely_commuting_trigger?(t) do
    text = String.downcase(to_string(Map.get(t, :text) || ""))
    modes = Map.get(t, :modes) || []

    modes == [] and text != "" and
      not Enum.any?(
        [
          "draw",
          "scry",
          "surveil",
          "look at",
          "search",
          "mill",
          "discard",
          "sacrifice",
          "create ",
          "target ",
          "if ",
          "then "
        ],
        &String.contains?(text, &1)
      ) and
      (text == "prowess" or
         String.contains?(text, "gets +") or
         String.contains?(text, "gains lifelink") or
         String.contains?(text, "deals 1 damage to each opponent") or
         String.contains?(text, "untap "))
  end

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
    stack = Map.get(proj, :stack, [])
    step = Map.get(proj, :step)

    cond do
      :pass_priority not in legal ->
        false

      stack == [] ->
        quiet_empty_stack_step?(proj, pid, step, legal)

      true ->
        own_top_of_stack_auto_yield?(proj, pid, hd(stack), legal)
    end
  end

  defp quiet_empty_stack_step?(proj, pid, :upkeep, legal) do
    if Map.get(proj, :active_player_id) == pid and has_upkeep_only_ability?(proj, legal) do
      false
    else
      true
    end
  end

  defp quiet_empty_stack_step?(proj, pid, step, legal) do
    active = Map.get(proj, :active_player_id)
    phase = Map.get(proj, :phase)
    eff_step = step || phase

    eff_step in @quiet_empty_stack_steps or
      (eff_step == :end_step and active == pid) or
      (eff_step == :postcombat_main and active != pid) or
      (eff_step == :precombat_main and active != pid and
         not active_has_attack_trigger?(proj, active)) or
      (eff_step in [:declare_attackers, :declare_blockers] and
         no_attackers?(Map.get(proj, :combat))) or
      (eff_step == :declare_attackers and
         not defender_has_untapped_creature?(proj, active) and
         (active == pid or not has_blocker_creator_or_untapper?(proj, legal)))
  end

  defp defender_has_untapped_creature?(proj, active_pid) do
    proj
    |> Map.get(:battlefield, [])
    |> Enum.any?(fn obj ->
      obj.controller_id != active_pid and
        :creature in Map.get(obj, :types, []) and
        not Map.get(obj, :tapped?, false)
    end)
  end

  defp has_blocker_creator_or_untapper?(proj, legal) do
    by_id = StateFormatter.index_objects(proj)

    Enum.any?(legal, fn
      :pass_priority ->
        false

      :concede ->
        false

      {:activate_mana_ability, _, _} ->
        false

      {:cast_spell, oid, _opts} ->
        spell_can_make_or_untap_blocker?(Map.get(by_id, oid))

      {:cast_spell, oid} ->
        spell_can_make_or_untap_blocker?(Map.get(by_id, oid))

      {:activate_ability, oid, ab_id} ->
        ability_can_make_or_untap_blocker?(Map.get(by_id, oid), ab_id)

      _other ->
        true
    end)
  end

  defp spell_can_make_or_untap_blocker?(nil), do: true

  defp spell_can_make_or_untap_blocker?(obj) do
    :creature in Map.get(obj, :types, []) or
      Enum.any?(Map.get(obj, :abilities, []), fn ab ->
        down = String.downcase(to_string(Map.get(ab, :text, "")))
        Enum.any?(["create ", "becomes a", "untap "], &String.contains?(down, &1))
      end)
  end

  defp ability_can_make_or_untap_blocker?(nil, _ab_id), do: true

  defp ability_can_make_or_untap_blocker?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)
        Enum.any?(["create ", "becomes a", "untap ", "cycling"], &String.contains?(down, &1))

      _ ->
        true
    end
  end

  defp active_has_attack_trigger?(proj, active_pid) do
    proj
    |> Map.get(:battlefield, [])
    |> Enum.any?(fn obj ->
      obj.controller_id == active_pid and
        :creature in Map.get(obj, :types, []) and
        not Map.get(obj, :tapped?, false) and
        Enum.any?(Map.get(obj, :abilities, []), fn ab ->
          down = String.downcase(to_string(Map.get(ab, :text, "")))
          String.contains?(down, "whenever ") and String.contains?(down, "attacks")
        end)
    end)
  end

  defp has_upkeep_only_ability?(proj, legal) do
    by_id = StateFormatter.index_objects(proj)

    Enum.any?(legal, fn
      {:activate_ability, oid, ab_id} ->
        case Map.get(by_id, oid) do
          %{abilities: abs} ->
            Enum.any?(abs, fn ab ->
              Map.get(ab, :id) == ab_id and
                String.contains?(String.downcase(ab[:text] || ""), "during your upkeep")
            end)

          _ ->
            false
        end

      _ ->
        false
    end)
  end

  defp own_top_of_stack_auto_yield?(proj, pid, top, legal) do
    if Map.get(top, :controller_id) == pid do
      not untap_trigger_response_window?(proj, pid, top, legal) and
        not own_wipe_save_response_window?(proj, pid, top, legal)
    else
      false
    end
  end

  defp own_wipe_save_response_window?(proj, pid, top, legal) do
    info = Map.get(top, :stack_info, %{})

    text =
      String.downcase(
        to_string(
          Map.get(info, :rules_text) || Map.get(info, :text) ||
            Enum.map_join(Map.get(top, :abilities, []), " ", &to_string(Map.get(&1, :text, "")))
        )
      )

    if String.contains?(text, "destroy all") do
      by_id = StateFormatter.index_objects(proj)

      Enum.any?(legal, fn
        {:activate_ability, oid, ab_id} ->
          case Map.get(by_id, oid) do
            %{controller_id: ^pid} = obj ->
              case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
                %{text: ab_t} when is_binary(ab_t) ->
                  down = String.downcase(ab_t)

                  Enum.any?(
                    ["phases out", "regenerate", "indestructible", "sacrifice "],
                    &String.contains?(down, &1)
                  )

                _ ->
                  false
              end

            _ ->
              false
          end

        _ ->
          false
      end)
    else
      false
    end
  end

  defp untap_trigger_response_window?(proj, pid, top, legal) do
    info = Map.get(top, :stack_info, %{})
    text = String.downcase(to_string(Map.get(info, :rules_text) || Map.get(info, :text) || ""))

    if String.contains?(text, "untap") do
      by_id = StateFormatter.index_objects(proj)

      Enum.any?(legal, fn
        {:activate_ability, oid, ab_id} ->
          case Map.get(by_id, oid) do
            %{controller_id: ^pid, tapped?: false} = obj ->
              has_tap_ability?(obj, ab_id)

            _ ->
              false
          end

        _ ->
          false
      end)
    else
      false
    end
  end

  defp has_tap_ability?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: t} when is_binary(t) ->
        case String.split(t, ":", parts: 2) do
          [cost, _] -> String.contains?(cost, "{T}")
          _ -> false
        end

      _ ->
        false
    end
  end

  defp no_attackers?(nil), do: true
  defp no_attackers?(%{attackers: []}), do: true
  defp no_attackers?(%{attackers: nil}), do: true
  defp no_attackers?(_), do: false
end
