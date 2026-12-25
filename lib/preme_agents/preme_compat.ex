defmodule PremeAgents.PremeCompat do
  @moduledoc """
  Startup compatibility check verifying that the loaded `preme` dependency
  provides the required P13 engine features (`f2a5459` or newer):
    * P3a E28 private mana activation IDs, composed entry parts, departure rechecks,
      and public face-down combatant IDs in `Preme.Projection.filter_events/4`
    * P9 `Preme.Projection.mana_summary/2` (single-counted floating pool estimate)
    * P9 `Preme.LegalActions.reachability/3` (three-valued commit/payment reachability)
    * P9 `Preme.PaymentPlanner.feasibility/3` (three-valued policy-aware payment feasibility)
    * P9 `Preme.Prompt.Choices.trivial_answer/1` on projected repeatable `:choose_modes`
    * P9 `Preme.Playtest.StateFormatter.describe_legal_action/2` face/method formatting
    * P12 `Preme.LegalActions.choice_bounds/3` (bounded `:choose_x` / `:choose_squad`
      reachability, upper-bound proofs, uniqueness, and impossibility proofs)
    * P13 projected `{:optional_amount, _}` descriptor, replayable
      `{:auto_pay_optional_x, x, policy}` execution in `Preme.Playtest.Attempt`,
      and fail-closed policy/action validation
  """

  @required_preme_commit "f2a5459"

  @spec check!() :: :ok
  def check! do
    case check() do
      :ok ->
        :ok

      {:error, missing} ->
        raise """
        Incompatible `preme` dependency: required commit #{@required_preme_commit} or newer \
        (missing: #{Enum.join(missing, ", ")}).
        Point PREME_PATH at a local PREME checkout at #{@required_preme_commit} or later \
        (for example, PREME_PATH=../preme).
        """
    end
  end

  @spec check() :: :ok | {:error, [String.t()]}
  def check do
    checks = [
      {"structured damage triggers", exported?(Preme.IR.DamageTrigger, :validate, 1)},
      {"Preme.Prompt.StackContext.next_activation_id/1 (E28 mana activation IDs)",
       exported?(Preme.Prompt.StackContext, :next_activation_id, 1)},
      {"Preme.Templates.Decoder.Replacements.decode_entry_parts/1 (P3a entry parts)",
       exported?(Preme.Templates.Decoder.Replacements, :decode_entry_parts, 1)},
      {"Preme.Replacements.active_sub_object_departed?/2 (P3a entry payment recheck)",
       exported?(Preme.Replacements, :active_sub_object_departed?, 2)},
      {"public object_id (name: nil) for face-down attackers and blockers in Projection.filter_events/4",
       face_down_combatant_ids?()},
      {"Preme.Projection.mana_summary/2 (P9 single-counted floating mana estimate)",
       exported?(Preme.Projection, :mana_summary, 2)},
      {"Preme.LegalActions.reachability/3 (P9 three-valued reachability)",
       exported?(Preme.LegalActions, :reachability, 3)},
      {"Preme.PaymentPlanner.feasibility/3 (P9 three-valued payment feasibility)",
       exported?(Preme.PaymentPlanner, :feasibility, 3)},
      {"Preme.Prompt.Choices.trivial_answer/1 on projected repeatable :choose_modes (P9)",
       projected_repeatable_modes_trivial_answer?()},
      {"Preme.Playtest.StateFormatter.describe_legal_action/2 multi-face and turn_face_up options (P9)",
       describe_legal_action_p9?()},
      {"Preme.LegalActions.choice_bounds/3 (P12 bounded choice proofs)", choice_bounds_p12?()},
      {"Preme P13 optional_amount descriptor and replayable :auto_pay_optional_x execution",
       optional_x_p13?()}
    ]

    case for({label, false} <- checks, do: label) do
      [] -> :ok
      missing -> {:error, missing}
    end
  end

  defp exported?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  defp projected_repeatable_modes_trivial_answer? do
    if exported?(Preme.Prompt.Choices, :trivial_answer, 1) do
      p_choice = %{
        kind: :choose_modes,
        options: %{min: 2, max: 2, allow_repeat?: true, legal_modes: [1, 2]}
      }

      p_forced = %{
        kind: :choose_modes,
        options: %{min: 3, max: 3, allow_repeat?: true, legal_modes: [1]}
      }

      Preme.Prompt.Choices.trivial_answer(p_choice) == :none and
        Preme.Prompt.Choices.trivial_answer(p_forced) == {:ok, [1, 1, 1]}
    else
      false
    end
  rescue
    _ -> false
  end

  defp describe_legal_action_p9? do
    if exported?(Preme.Playtest.StateFormatter, :describe_legal_action, 2) do
      proj = %{
        players: %{},
        battlefield: [
          %{
            object_id: 1,
            name: nil,
            types: [:creature],
            power: 2,
            toughness: 2,
            face_down?: true,
            face_up: %{name: "Angel"}
          }
        ],
        stack: [],
        exile: [],
        command: []
      }

      d1 =
        Preme.Playtest.StateFormatter.describe_legal_action(
          {:special_action, 1, :turn_face_up, %{using: :morph}},
          proj
        )

      d2 =
        Preme.Playtest.StateFormatter.describe_legal_action(
          {:cast_spell, 2, %{using: :normal, face: 2}},
          proj
        )

      String.contains?(d1, "via morph") and String.contains?(d2, "face 2")
    else
      false
    end
  rescue
    _ -> false
  end

  defp choice_bounds_p12? do
    if exported?(Preme.LegalActions, :choice_bounds, 3) do
      spell = %Preme.CardDefinition{
        oracle_id: "compat-x-spell",
        name: "Compat X Spell",
        layout: "normal",
        types: [:sorcery],
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        colors: [:red],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ],
        supported?: true
      }

      with {:ok, st0, labels} <-
             Preme.Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: :a,
               step: :precombat_main,
               players: %{
                 a: %{hand: [%{label: :spell, card_def: spell}]},
                 b: %{}
               },
               seed: 1
             }),
           {:error, :no_pending_prompt} <- Preme.LegalActions.choice_bounds(st0, :a, []),
           st1 = update_in(st0.players[:a].mana_pool, &Preme.ManaPool.add(&1, :R, 1)),
           oid = Preme.Projection.omniscient(st1).entity_to_object[labels.spell],
           {:awaiting_input, :a, %{id: pid, kind: :choose_x}, st2, _} <-
             Preme.Engine.handle_action(st1, :a, {:cast_spell, oid, %{using: :normal}}),
           {:ok,
            %{
              kind: :choose_x,
              stage: :commit,
              reachable_values: [0],
              upper_bound: 0,
              upper_bound_proof: :payment_bound,
              proven_unique?: true,
              unique_value: 0,
              proven_impossible?: false
            }} <- Preme.LegalActions.choice_bounds(st2, :a, prompt_id: pid) do
        true
      else
        _ -> false
      end
    else
      false
    end
  rescue
    _ -> false
  end

  defp optional_x_p13? do
    tomb = %Preme.CardDefinition{
      oracle_id: "compat-p13-tomb",
      name: "Compat Tomb",
      layout: "normal",
      types: [:land],
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          mana_ability?: true,
          source_zones: [:battlefield],
          cost: [:tap],
          effect: {:seq, [{:add_mana, :C, 2}, {:deal_damage, :controller, 2}]},
          text: "{T}: Add {C}{C}. Compat Tomb deals 2 damage to you."
        }
      ],
      supported?: true
    }

    with {:ok, st0, _} <-
           Preme.Engine.from_setup(%{
             turn_order: [:a, :b],
             active_player_id: :a,
             step: :precombat_main,
             players: %{a: %{life: 20, battlefield: [%{card_def: tomb}]}, b: %{life: 20}},
             seed: 1
           }),
         {:awaiting_input, :a, %{kind: :pay_optional_cost}, opt_st, _} <-
           Preme.Effects.VM.run(
             st0,
             {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
              %{
                if_paid: {:change_life, :gain, :controller, :x},
                if_not_paid: {:change_life, :lose, :controller, 5}
              }},
             %{controller_id: :a, source_object_id: nil}
           ),
         %{
           choice_spec:
             {:optional_amount,
              %{
                attempt_action: :auto_pay_optional_x,
                zero_distinct_from_decline?: true,
                attempt_policies: [:auto, :lands_only, :all_sources]
              }}
         } <- Preme.Projection.describe_prompt(opt_st, :a),
         {:error, :invalid_source_policy} <-
           Preme.PaymentPlanner.feasibility(opt_st, :a, x_value: 2, sources: :bogus),
         {:error, :insufficient_mana} <-
           Preme.Playtest.Attempt.run(opt_st, :a, {:auto_pay_optional_x, 2, :auto}, []),
         {:error, :invalid_optional_x_action} <-
           Preme.Playtest.Attempt.run(opt_st, :a, {:auto_pay_optional_x}, []),
         {:ok, paid, _} <-
           Preme.Playtest.Attempt.run(opt_st, :a, {:auto_pay_optional_x, 2, :all_sources}, []) do
      paid.pending_prompt == nil and paid.players[:a].life == 20
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp face_down_combatant_ids? do
    bear = %Preme.CardDefinition{
      oracle_id: "compat-bear",
      name: "Compat Bear",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      supported?: true
    }

    with {:ok, s, _} <-
           Preme.Engine.from_setup(%{
             turn_order: [:a, :b],
             players: %{
               a: %{battlefield: [%{card_def: bear}]},
               b: %{battlefield: [%{card_def: bear}]}
             },
             seed: 1
           }),
         [aid] <- Enum.filter(s.zones[:battlefield], &(s.objects[&1].controller_id == :a)),
         [bid] <- Enum.filter(s.zones[:battlefield], &(s.objects[&1].controller_id == :b)) do
      s =
        s
        |> put_in([Access.key(:objects), aid, Access.key(:face_down?)], true)
        |> put_in([Access.key(:objects), bid, Access.key(:face_down?)], true)

      events = [
        %Preme.Events.DeclareAttackers{player_id: :a, attackers: %{aid => {:player, :b}}},
        %Preme.Events.DeclareBlockers{player_id: :b, blockers: %{bid => [aid]}}
      ]

      atk_ok? =
        match?(
          [
            %{type: :declare_attackers, attackers: [%{attacker: %{object_id: ^aid, name: nil}}]},
            %{type: :declare_blockers, blockers: [%{attacker: %{object_id: ^aid, name: nil}}]}
          ],
          Preme.Projection.filter_events(events, s, s, :b)
        )

      blk_ok? =
        match?(
          [
            %{type: :declare_attackers},
            %{type: :declare_blockers, blockers: [%{blocker: %{object_id: ^bid, name: nil}}]}
          ],
          Preme.Projection.filter_events(events, s, s, :a)
        )

      atk_ok? and blk_ok?
    else
      _ -> false
    end
  end
end
