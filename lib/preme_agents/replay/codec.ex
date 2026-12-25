defmodule PremeAgents.Replay.Codec do
  @moduledoc """
  Lossless, human-inspectable JSON (+ gzip) codec for PREME TV replay files.

  Standard JSON maps directly to string-keyed maps, lists, numbers, booleans,
  and `nil`. Elixir-specific terms that appear inside `Preme.Projection` and
  `Preme.Events` are tagged compactly so `zcat replay.json.gz | jq .` remains
  readable while round-tripping losslessly into the exact maps, atoms, tuples,
  and integer-keyed maps expected by `Motion.Cues`, `GameLog`, and
  `BoardComponents`:

    * Atoms -> `%{"$a" => "precombat_main"}`
    * Tuples -> `%{"$t" => [...]}`
    * Atom-keyed maps -> `%{"$ak" => true, "turn_number" => 1, ...}`
    * Mixed / non-string-keyed maps -> `%{"$pairs" => [[k, v], ...]}`
  """

  # Reference standard engine/UI atoms so `String.to_existing_atom/1` always
  # resolves them even on a cold BEAM before a game has run.
  @known_atoms [
    :W,
    :U,
    :B,
    :R,
    :G,
    :C,
    :generic,
    :jev,
    :gemini,
    :heuristic,
    :live,
    :mixed,
    :demo,
    :preset,
    :classic,
    :custom,
    :in_progress,
    :finished,
    :pregame,
    :beginning,
    :precombat_main,
    :combat,
    :postcombat_main,
    :ending,
    :untap,
    :upkeep,
    :draw,
    :beginning_of_combat,
    :declare_attackers,
    :declare_blockers,
    :first_strike_damage,
    :combat_damage,
    :end_of_combat,
    :end_step,
    :cleanup,
    :hand,
    :library,
    :battlefield,
    :graveyard,
    :stack,
    :exile,
    :command,
    :probability,
    :yes_no,
    :score,
    :priority,
    :mulligan,
    :mulligan_bottom,
    :play_draw,
    :attackers,
    :blockers,
    :targets,
    :modes,
    :confirm_may,
    :kicker,
    :scry,
    :surveil,
    :choose_cards,
    :choose_color,
    :choose_option,
    :choose_x,
    :choose_squad,
    :pay_optional_cost,
    :choose_keep_per_type,
    :choose_objects,
    :sacrifice_objects,
    :order_library_cards,
    :search_library,
    :discard,
    :earlier_choices,
    :choice,
    :victim_id,
    :position,
    :top,
    :bottom,
    :option,
    :objects,
    :creature,
    :land,
    :instant,
    :sorcery,
    :artifact,
    :enchantment,
    :planeswalker,
    :basic,
    :legendary,
    :snow,
    :win,
    :draw,
    :player,
    :object,
    :stack_object,
    :spell,
    :ability,
    :triggered,
    :activated,
    :turn_started,
    :step_changed,
    :phase_changed,
    :move_zone,
    :cast_spell,
    :resolve_spell,
    :resolve_ability,
    :counter_stack_object,
    :activate_ability,
    :trigger_queued,
    :play_land,
    :draw_card,
    :damage_dealt,
    :life_changed,
    :tap_permanent,
    :untap_permanent,
    :mana_added,
    :mana_spent,
    :attackers_declared,
    :blockers_declared,
    :counters_changed,
    :token_created,
    :mulligan_taken,
    :opening_hand_kept,
    :game_ended,
    :commentary,
    :speaker,
    :role,
    :voice,
    :pbp,
    :color,
    :intro,
    :play,
    :swing,
    :lethal,
    :wrap,
    :prompt_requests,
    :field,
    :observation,
    :questions,
    :question_key,
    :question_keys,
    :choice_probabilities,
    :chosen_key,
    :yes_answer,
    :yes_prob,
    :summoning_sick_ids,
    :provenance,
    :decision_options,
    :temperature,
    :debias_margin,
    :combat_math?,
    :anti_vote_split?,
    :unrecorded_options,
    :shared_choice_mode,
    :strategy_guide,
    :known_opp_hand,
    :smart_pass?,
    :previously_cancelled,
    :offered_actions,
    :build_check,
    :fixture,
    :verified,
    :preme_rev,
    :preme_dirty?,
    :preme_agents_rev,
    :preme_agents_dirty?,
    :metric,
    :kind,
    :label,
    :scripted?,
    :policy_proposal,
    :attempted_action,
    :applied_action,
    :substituted?,
    :rolled_back_by,
    :findings_count,
    :substitutions,
    :confirmed_legal?,
    :recovery,
    :path,
    :reason,
    :rejections,
    :applied_source,
    :attempt_index,
    :attempted,
    :prompt_fallback,
    :priority_pass_fallback,
    :pay_mana_cancel,
    :auto_prompt_cancel,
    :optional_cost_fallback,
    :terminal_failure,
    :auto_pay_mana,
    :auto_pay_all_sources,
    :auto_pay_optional,
    :no_payable_x,
    :no_payable_squad,
    :no_payable_hybrid,
    :unpayable_prompt,
    :definitely_unpayable,
    :engine_forced,
    :proven_impossible,
    :proven_unique,
    :trivial_answer,
    :candidate_source,
    :fallback_true,
    :fallback_decline,
    :payment_stalled,
    :model,
    :empty,
    :cancel,
    :broadcast?,
    :bottom_player_id,
    :top_player_id,
    :face_down?,
    :face_up,
    :revealed_to_broadcast?,
    :mana_ability?,
    :stack_object_id,
    :source,
    :cards_shown,
    :viewers,
    :card_foretold,
    :turned_face_up,
    :became_plotted,
    :optional_x_sources,
    :optional_x_policy,
    :optional_x_decision,
    :auto_pay_optional_x,
    :auto_pay_x,
    :pay_x,
    :all_sources,
    :auto,
    :lands_only,
    :decline,
    :pay,
    :pool,
    :malformed,
    :permitted_policy,
    :explicit_opt_in?,
    :manland_exclude_oid,
    :verified_values,
    :unknown_values,
    :excluded_values,
    :out_of_window?,
    :optional_x_payment_rejected,
    :amount,
    :source_policy,
    :insufficient_mana,
    :invalid_source_policy,
    :invalid_x_value,
    :invalid_optional_x_action,
    :invalid_optional_cost_response,
    :not_optional_x_payment,
    :unsure,
    :set_aside_sources
  ]

  @doc false
  def known_atoms, do: @known_atoms

  @spec encode_gzip!(term()) :: binary()
  def encode_gzip!(term) do
    term
    |> encode_term()
    |> JSON.encode!()
    |> :zlib.gzip()
  end

  @spec decode_gzip(binary()) :: {:ok, term()} | {:error, term()}
  def decode_gzip(binary) when is_binary(binary) do
    with {:ok, json} <- safe_gunzip(binary),
         {:ok, raw} <- JSON.decode(json) do
      {:ok, decode_term(raw)}
    end
  rescue
    e -> {:error, {:decode_failed, Exception.message(e)}}
  end

  @spec encode_term(term()) :: term()
  def encode_term(nil), do: nil
  def encode_term(v) when is_boolean(v), do: v
  def encode_term(v) when is_number(v), do: v
  def encode_term(v) when is_binary(v), do: v
  def encode_term(v) when is_atom(v), do: %{"$a" => Atom.to_string(v)}

  def encode_term(v) when is_list(v) do
    Enum.map(v, &encode_term/1)
  end

  def encode_term(v) when is_tuple(v) do
    %{"$t" => v |> Tuple.to_list() |> Enum.map(&encode_term/1)}
  end

  def encode_term(%_{} = struct) do
    struct |> Map.from_struct() |> encode_term()
  end

  def encode_term(map) when is_map(map) do
    keys = Map.keys(map)

    cond do
      keys == [] ->
        %{}

      Enum.all?(keys, &is_atom/1) ->
        map
        |> Map.new(fn {k, v} -> {Atom.to_string(k), encode_term(v)} end)
        |> Map.put("$ak", true)

      Enum.all?(keys, &is_binary/1) and not reserved_tag_map?(map) ->
        Map.new(map, fn {k, v} -> {k, encode_term(v)} end)

      true ->
        pairs = Enum.map(map, fn {k, v} -> [encode_term(k), encode_term(v)] end)
        %{"$pairs" => pairs}
    end
  end

  @spec decode_term(term()) :: term()
  def decode_term(%{"$a" => name}) when is_binary(name), do: decode_atom(name)

  def decode_term(%{"$t" => items}) when is_list(items) do
    items |> Enum.map(&decode_term/1) |> List.to_tuple()
  end

  def decode_term(%{"$pairs" => pairs}) when is_list(pairs) do
    Map.new(pairs, fn [k, v] -> {decode_term(k), decode_term(v)} end)
  end

  def decode_term(%{"$ak" => true} = map) do
    map
    |> Map.delete("$ak")
    |> Map.new(fn {k, v} -> {decode_atom(k), decode_term(v)} end)
  end

  def decode_term(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, decode_term(v)} end)
  end

  def decode_term(list) when is_list(list) do
    Enum.map(list, &decode_term/1)
  end

  def decode_term(other), do: other

  defp reserved_tag_map?(map) do
    Map.has_key?(map, "$a") or Map.has_key?(map, "$t") or
      Map.has_key?(map, "$ak") or Map.has_key?(map, "$pairs")
  end

  defp decode_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> String.to_atom(name)
  end

  defp safe_gunzip(binary) do
    {:ok, :zlib.gunzip(binary)}
  rescue
    e -> {:error, {:gunzip_failed, Exception.message(e)}}
  end
end
