defmodule PremeAgents.ActionDedup do
  @moduledoc """
  Deduplicates functionally identical legal actions and card choices before
  sending them to a decision model.

  Without deduplication, holding two copies of `Annul` or `Wrath of God` (or
  controlling three identical `Celestial Colonnade`s) splits probability mass
  across duplicate options so `Pass priority` can win argmax even when the
  combined probability of taking the action is higher.
  """

  alias Preme.Playtest.StateFormatter
  alias PremeAgents.ModelContext

  @max_action_ability_len 360

  @doc """
  Removes strictly dominated / no-op actions from priority choices:

    * Redundant self-animation activations on lands that are already creatures,
      already have the same animation on the stack, are tapped with no sacrifice
      outlet, or on the opponent's empty-stack main/end steps.
    * No-op Equipment `Equip` activations when already attached to the
      controller's only creature.
    * Nonbasic land destruction (`Wasteland`, `Tectonic Edge`) when the
      opponent controls zero nonbasic lands.
    * Pure counterspells when there is no opponent spell on the stack.
    * Temporary combat-only pump/regenerate activations on the opponent's
      empty-stack main/end steps.

  Preserves any ability that mentions `whenever`, `target`, `counter`, `draw`,
  `damage`, or `life` so multi-trigger/targeted/value abilities are never pruned.
  """
  @spec prune_redundant_actions([term()], map()) :: [term()]
  def prune_redundant_actions(actions, proj) when is_list(actions) and is_map(proj) do
    bf = Map.get(proj, :battlefield, [])
    bf_by_id = Map.new(bf, &{&1.object_id, &1})
    all_by_id = StateFormatter.index_objects(proj)
    stack_abilities = pending_stack_abilities(proj)

    Enum.reject(actions, fn act ->
      redundant_manland_animation?(act, bf_by_id, stack_abilities, proj) or
        redundant_equipment_reequip?(act, bf_by_id, bf) or
        pointless_nonbasic_land_destruction?(act, bf_by_id, bf) or
        pointless_self_counterspell?(act, all_by_id, proj) or
        pointless_buff_aura_without_creatures?(act, all_by_id, bf) or
        pointless_targeted_removal_without_opp_targets?(act, all_by_id, bf) or
        pointless_empty_hand_discard?(act, all_by_id, proj) or
        pointless_defensive_protection_instant?(act, all_by_id, bf, proj) or
        pointless_instant_temp_pump_spell?(act, all_by_id, bf, proj) or
        pointless_opp_main_combat_ability?(act, bf_by_id, bf, proj)
    end)
  end

  @doc """
  Prunes normal `{:cast_spell, oid, opts}` actions from `unsure_actions` whose
  minimum mana cost strictly exceeds the player's available mana (untapped mana
  sources + floating mana pool), while preserving any spell with cost-reduction
  mechanics (`Affinity`, `Convoke`, `Delve`, `Improvise`, or alternative/morph
  casting methods).
  """
  @spec prune_unpayable_unsure([term()], [term()], map(), String.t()) :: [term()]
  def prune_unpayable_unsure(actions, [], _proj, _pid), do: actions

  def prune_unpayable_unsure(actions, unsure_actions, proj, pid)
      when is_list(actions) and is_list(unsure_actions) and is_map(proj) and
             (is_binary(pid) or is_atom(pid)) do
    unsure_set = MapSet.new(unsure_actions)
    avail = total_available_mana(proj, pid)
    profile = ModelContext.analyze_mana_sources(proj, pid)
    by_id = StateFormatter.index_objects(proj)

    budget = %{
      avail: avail,
      color_caps: max_producible_by_color(profile, proj, pid),
      untapped_creatures: count_untapped_creatures(proj, pid),
      gy_count: length(get_in(proj, [:players, pid, :graveyard]) || [])
    }

    Enum.reject(actions, fn act ->
      MapSet.member?(unsure_set, act) and unpayable_unsure_cast?(act, by_id, budget)
    end)
  end

  @doc """
  Returns total available mana for `pid`: untapped mana sources (accounting for
  multi-mana tribal producers like `Elvish Archdruid` and `Heritage Druid`),
  sacrifice mana potential (like `Skirk Prospector`), and floating mana pool.
  """
  @spec total_available_mana(map(), String.t()) :: non_neg_integer()
  def total_available_mana(proj, pid) when is_map(proj) and (is_binary(pid) or is_atom(pid)) do
    sources = StateFormatter.count_untapped_mana_sources(proj, pid)

    pool_total =
      proj
      |> get_in([:players, pid, :mana_pool])
      |> case do
        pool when is_map(pool) -> pool |> Map.values() |> Enum.sum()
        _ -> 0
      end

    profile = ModelContext.analyze_mana_sources(proj, pid)
    sac_extra = estimate_sac_mana_upper_bound(proj, pid, profile.sac)
    rich_total = profile.regular_total + Map.get(profile, :bonus_total, 0) + sac_extra

    supply = get_in(proj, [:players, pid, :mana_supply, :untapped_sources]) || 0
    max(max(sources, supply) + pool_total, rich_total)
  end

  defp estimate_sac_mana_upper_bound(_proj, _pid, []), do: 0

  defp estimate_sac_mana_upper_bound(proj, pid, _sac) do
    proj
    |> Map.get(:battlefield, [])
    |> Enum.count(fn obj ->
      obj.controller_id == pid and :creature in Map.get(obj, :types, [])
    end)
  end

  @doc """
  Deduplicates priority `actions` against `proj`, returning a list of
  `{representative_action, api_desc, pretty_desc}` tuples in deterministic order.
  """
  @spec dedup_legal_actions([term()], map(), (term(), map() -> String.t())) ::
          [{term(), String.t(), String.t()}]
  def dedup_legal_actions(actions, proj, pretty_fun) when is_list(actions) do
    by_id = StateFormatter.index_objects(proj)
    attached_map = equivalence_context(proj)

    {groups, order_rev} =
      Enum.reduce(actions, {%{}, []}, fn act, {acc, order} ->
        key = legal_action_key(act, by_id, attached_map)

        if Map.has_key?(acc, key) do
          {Map.update!(acc, key, fn {rep, n} -> {rep, n + 1} end), order}
        else
          {Map.put(acc, key, {act, 1}), [key | order]}
        end
      end)

    mana_profile =
      if is_binary(Map.get(proj, :viewer_id)),
        do: ModelContext.analyze_mana_sources(proj, proj.viewer_id),
        else: nil

    my_life = get_in(proj, [:players, Map.get(proj, :viewer_id), :life])

    order_rev
    |> Enum.reverse()
    |> Enum.map(fn key ->
      {rep, count} = Map.fetch!(groups, key)
      base_api = describe_action_rich(rep, proj, by_id)

      api_desc =
        base_api
        |> append_copy_note(count, rep)
        |> append_mana_cost_warnings(rep, by_id, mana_profile, my_life)

      pretty = pretty_fun.(rep, proj)
      {rep, api_desc, pretty}
    end)
  end

  @doc """
  Deduplicates functionally identical `{:object, oid}` targets (while keeping
  `{:player, pid}` targets and distinct permanents separate), returning
  `{representative_target, count}` pairs in first-seen order.
  """
  @spec dedup_targets([term()], map()) :: [{term(), pos_integer()}]
  def dedup_targets(targets, proj) when is_list(targets) do
    by_id = StateFormatter.index_objects(proj)
    attached_map = equivalence_context(proj)

    {groups, order_rev} =
      Enum.reduce(targets, {%{}, []}, fn tgt, {acc, order} ->
        key = target_equivalence_key(tgt, by_id, attached_map)

        if Map.has_key?(acc, key) do
          {Map.update!(acc, key, fn {rep, n} -> {rep, n + 1} end), order}
        else
          {Map.put(acc, key, {tgt, 1}), [key | order]}
        end
      end)

    order_rev
    |> Enum.reverse()
    |> Enum.map(&Map.fetch!(groups, &1))
  end

  defp target_equivalence_key({:player, pid}, _by_id, _att), do: {:player, pid}

  defp target_equivalence_key({:object, oid}, by_id, att) when is_integer(oid),
    do: {:object, object_equivalence_key(Map.get(by_id, oid), oid, att)}

  defp target_equivalence_key(other, _by_id, _att), do: {:other, other}

  defp describe_action_rich({:activate_ability, oid, ab_id}, _proj, by_id) do
    obj = Map.get(by_id, oid)
    name = (obj && obj.name) || "##{oid}"
    ab_text = find_full_ability_text(obj, ab_id)
    "Activate #{name} [##{oid}]: #{ab_text}"
  end

  defp describe_action_rich({:cast_spell, oid, opts} = act, proj, by_id) when is_map(opts) do
    obj = Map.get(by_id, oid)
    using = Map.get(opts, :using) || Map.get(opts, :method) || :normal

    case {using, obj} do
      {:morph, %{name: name} = o} ->
        morph_note = extract_matching_ability(o, "morph")
        extra = if morph_note != "", do: " (#{morph_note})", else: ""
        "Cast [##{oid}] #{name} FACE-DOWN via Morph for {3} as 2/2 creature#{extra}"

      {:alternative, %{name: name} = o} ->
        alt_note = extract_matching_ability(o, "rather than pay")
        extra = if alt_note != "", do: " — #{alt_note}", else: ""
        "Cast [##{oid}] #{name} via alternative cost (0 mana)#{extra}"

      {:suspend, %{name: name} = o} ->
        susp_note = extract_matching_ability(o, "suspend")
        extra = if susp_note != "", do: " — #{susp_note}", else: ""
        "Suspend [##{oid}] #{name}#{extra}"

      _ ->
        StateFormatter.describe_legal_action(act, proj)
    end
  end

  defp describe_action_rich({:special_action, oid, :turn_face_up, _opts}, _proj, by_id) do
    case Map.get(by_id, oid) do
      %{name: name} = obj when is_binary(name) ->
        morph_note = extract_matching_ability(obj, "morph")
        stats = if obj.power && obj.toughness, do: " (#{obj.power}/#{obj.toughness})", else: ""
        extra = if morph_note != "", do: " — #{morph_note}", else: ""
        "Turn [##{oid}] #{name}#{stats} FACE UP#{extra}"

      %{face_up: %{name: name} = fu} when is_binary(name) ->
        stats =
          if Map.get(fu, :power) && Map.get(fu, :toughness),
            do: " (#{fu.power}/#{fu.toughness})",
            else: ""

        "Turn [##{oid}] face up -> #{name}#{stats}!"

      _ ->
        "Turn [##{oid}] face up"
    end
  end

  defp describe_action_rich(act, proj, _by_id),
    do: StateFormatter.describe_legal_action(act, proj)

  defp find_full_ability_text(nil, ab_id), do: inspect(ab_id)

  defp find_full_ability_text(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) and text != "" ->
        if String.length(text) > @max_action_ability_len,
          do: String.slice(text, 0, @max_action_ability_len - 1) <> "…",
          else: text

      _ ->
        inspect(ab_id)
    end
  end

  defp extract_matching_ability(obj, needle) do
    obj
    |> Map.get(:abilities, [])
    |> Enum.find_value("", fn ab ->
      text = Map.get(ab, :text) || ""
      if String.contains?(String.downcase(text), needle), do: text
    end)
  end

  @doc """
  Deduplicates functionally identical `cards` (for single-card pick prompts such
  as `Impulse`, `Atog` sacrifice, or single-card discard), returning
  `{representative_card, count}` pairs in original first-seen order.
  """
  @spec dedup_cards([term()], map()) :: [{term(), pos_integer()}]
  def dedup_cards(cards, proj) when is_list(cards) do
    by_id = StateFormatter.index_objects(proj)
    attached_map = equivalence_context(proj)

    {groups, order_rev} =
      Enum.reduce(cards, {%{}, []}, fn card, {acc, order} ->
        key = card_equivalence_key(card, by_id, attached_map)

        if Map.has_key?(acc, key) do
          {Map.update!(acc, key, fn {rep, n} -> {rep, n + 1} end), order}
        else
          {Map.put(acc, key, {card, 1}), [key | order]}
        end
      end)

    order_rev
    |> Enum.reverse()
    |> Enum.map(&Map.fetch!(groups, &1))
  end

  @doc """
  Builds a map from battlefield host `object_id` to sorted visible attachment
  equivalence keys (preserving multiplicity), so two hosts carrying attachments
  with different counters, tapping, granted abilities, or identities are never
  merged while exchangeable identical attachments still collapse.

  Ignores incidental `:object_id` and `:attached_to` host IDs only when the
  attachment is exchangeable (visible identity and not referenced individually
  on the stack). Hidden identities (`name: nil`) and stack-referenced
  attachments remain `{:individual, object_id}`.
  """
  @spec attachments_by_host(map()) :: %{optional(integer()) => [term()]}
  def attachments_by_host(proj) when is_map(proj) do
    bf = Map.get(proj, :battlefield, [])
    bf_by_id = index_battlefield(bf)
    stack_ids = MapSet.new(stack_referenced_object_ids(proj))
    individual_ids = propagate_attached_hosts(stack_ids, proj)
    build_attachments_by_host(bf, bf_by_id, individual_ids)
  end

  @doc """
  Builds the full equivalence context used by action, target, card, and combat
  deduplication.

  Includes visible attachment state from `attachments_by_host/1`, individual
  markers for stack-referenced objects (and active combatants when
  `:combat_individuals?` is `true`, the default), and exchangeable battlefield
  grantor signatures so reciprocal or equal-attachment Layer 6 grants do not
  split otherwise identical permanents on incidental grantor IDs.
  """
  @spec equivalence_context(map(), keyword()) :: map()
  def equivalence_context(proj, opts \\ []) when is_map(proj) and is_list(opts) do
    bf = Map.get(proj, :battlefield, [])
    bf_by_id = index_battlefield(bf)

    combat_ids =
      if Keyword.get(opts, :combat_individuals?, true) do
        combat = proj[:combat] || %{}
        attackers = combat[:attackers] || []
        blockers = combat[:blockers] || []

        Enum.flat_map(attackers, fn a ->
          [a.attacker_id | a[:blocked_by] || a[:blockers] || []]
        end) ++
          Enum.map(blockers, & &1.blocker_id)
      else
        []
      end

    stack_ids = stack_referenced_object_ids(proj)
    individual_ids = propagate_attached_hosts(MapSet.new(combat_ids ++ stack_ids), proj)
    att_by_host = build_attachments_by_host(bf, bf_by_id, individual_ids)
    grantors = build_grantor_index(bf, bf_by_id, att_by_host, individual_ids)

    att_by_host
    |> then(fn base ->
      Enum.reduce(individual_ids, base, &Map.put(&2, {:individual, &1}, true))
    end)
    |> Map.put(:__grantors__, grantors)
  end

  @doc """
  Returns an equivalence key for a battlefield permanent or hand/library card,
  used to collapse symmetric copies in combat and card-pick deduplication.
  """
  @spec object_equivalence_key(map() | nil, integer() | term(), map()) :: term()
  def object_equivalence_key(nil, oid, _attached_map), do: {:unknown, oid}

  def object_equivalence_key(obj, oid, context) when is_map(obj) do
    # Keep individual combatants, stack-referenced objects, and hidden identities addressable.
    if Map.has_key?(context, {:individual, oid}) or is_nil(obj[:name]) do
      {:individual, oid}
    else
      {normalize_visible_object(obj, oid, :object, context), Map.get(context, oid, [])}
    end
  end

  defp index_battlefield(bf) when is_list(bf) do
    Enum.reduce(bf, %{}, fn
      %{object_id: oid} = obj, acc when is_integer(oid) -> Map.put(acc, oid, obj)
      _, acc -> acc
    end)
  end

  defp index_battlefield(_), do: %{}

  defp build_attachments_by_host(bf, bf_by_id, individual_ids) when is_list(bf) do
    base_sigs = build_base_signatures(bf, individual_ids)

    children_by_host =
      Enum.reduce(bf, %{}, fn
        %{object_id: oid, attached_to: host_id}, acc
        when is_integer(oid) and is_integer(host_id) ->
          Map.update(acc, host_id, [oid], &[oid | &1])

        _, acc ->
          acc
      end)

    Map.new(children_by_host, fn {host_id, att_oids} ->
      keys =
        att_oids
        |> Enum.map(
          &attachment_equivalence_key(
            &1,
            bf_by_id,
            children_by_host,
            individual_ids,
            base_sigs,
            MapSet.new([host_id])
          )
        )
        |> Enum.sort()

      {host_id, keys}
    end)
  end

  defp build_attachments_by_host(_, _, _), do: %{}

  defp build_base_signatures(bf, individual_ids) do
    Enum.reduce(bf, %{}, fn
      %{object_id: oid} = obj, acc when is_integer(oid) ->
        sig =
          if MapSet.member?(individual_ids, oid) or is_nil(obj[:name]) do
            {:individual, oid}
          else
            obj
            |> Map.drop([:object_id, :attached_to])
            |> sort_canonical_object_lists()
            |> Map.update(:abilities, [], fn abs ->
              if is_list(abs) do
                abs
                |> Enum.map(fn
                  ab when is_map(ab) -> Map.delete(ab, :id)
                  other -> other
                end)
                |> Enum.sort()
              else
                abs
              end
            end)
          end

        Map.put(acc, oid, sig)

      _, acc ->
        acc
    end)
  end

  defp attachment_equivalence_key(
         oid,
         bf_by_id,
         children_by_host,
         individual_ids,
         base_sigs,
         visited
       ) do
    case Map.get(bf_by_id, oid) do
      nil ->
        {:individual, oid}

      obj ->
        if MapSet.member?(individual_ids, oid) or is_nil(obj[:name]) or
             MapSet.member?(visited, oid) do
          {:individual, oid}
        else
          next_visited = MapSet.put(visited, oid)

          nested =
            children_by_host
            |> Map.get(oid, [])
            |> Enum.map(
              &attachment_equivalence_key(
                &1,
                bf_by_id,
                children_by_host,
                individual_ids,
                base_sigs,
                next_visited
              )
            )
            |> Enum.sort()

          {intrinsic_object_key(obj, oid, :attachment, individual_ids, base_sigs), nested}
        end
    end
  end

  defp build_grantor_index(bf, bf_by_id, att_by_host, individual_ids) when is_list(bf) do
    base_sigs = build_base_signatures(bf, individual_ids)

    children_by_host =
      Enum.reduce(bf, %{}, fn
        %{object_id: oid, attached_to: host_id}, acc
        when is_integer(oid) and is_integer(host_id) ->
          Map.update(acc, host_id, [oid], &[oid | &1])

        _, acc ->
          acc
      end)

    Enum.reduce(bf, %{}, fn
      %{object_id: oid} = obj, acc when is_integer(oid) ->
        entry =
          if MapSet.member?(individual_ids, oid) or is_nil(obj[:name]) do
            {:individual, oid}
          else
            case Map.get(obj, :attached_to) do
              host_id when is_integer(host_id) ->
                att_key =
                  attachment_equivalence_key(
                    oid,
                    bf_by_id,
                    children_by_host,
                    individual_ids,
                    base_sigs,
                    MapSet.new([host_id])
                  )

                {:attached, host_id, att_key}

              _ ->
                {:peer,
                 {intrinsic_object_key(obj, oid, :peer, individual_ids, base_sigs),
                  Map.get(att_by_host, oid, [])}}
            end
          end

        Map.put(acc, oid, entry)

      _, acc ->
        acc
    end)
  end

  defp build_grantor_index(_, _, _, _), do: %{}

  defp intrinsic_object_key(obj, oid, mode, individual_ids, base_sigs) do
    obj
    |> drop_incidental_object_fields(mode)
    |> sort_canonical_object_lists()
    |> Map.update(:abilities, [], fn abs ->
      if is_list(abs) do
        abs
        |> Enum.map(&normalize_intrinsic_ability(&1, oid, obj, mode, individual_ids, base_sigs))
        |> Enum.sort()
      else
        abs
      end
    end)
  end

  defp normalize_visible_object(obj, oid, mode, context) do
    grantors = Map.get(context, :__grantors__)

    obj
    |> drop_incidental_object_fields(mode)
    |> sort_canonical_object_lists()
    |> Map.update(:abilities, [], fn abs ->
      if is_list(abs) do
        abs
        |> Enum.map(&normalize_context_ability(&1, oid, obj, mode, grantors))
        |> Enum.sort()
      else
        abs
      end
    end)
  end

  defp drop_incidental_object_fields(obj, :attachment),
    do: Map.drop(obj, [:object_id, :attached_to])

  defp drop_incidental_object_fields(obj, :peer),
    do: Map.drop(obj, [:object_id, :attached_to])

  defp drop_incidental_object_fields(obj, :object),
    do: Map.drop(obj, [:object_id])

  @canonical_list_fields [
    :keywords,
    :keyword_spec,
    :repeatable_mana_colors,
    :types,
    :supertypes,
    :subtypes,
    :colors
  ]

  defp sort_canonical_object_lists(obj) do
    Enum.reduce(@canonical_list_fields, obj, fn field, acc ->
      case Map.get(acc, field) do
        list when is_list(list) -> Map.put(acc, field, Enum.sort(list))
        _ -> acc
      end
    end)
  end

  defp normalize_intrinsic_ability(ab, oid, obj, mode, individual_ids, base_sigs)
       when is_map(ab) do
    case Map.fetch(ab, :id) do
      {:ok, id} ->
        %{ab | id: normalize_intrinsic_ability_id(id, oid, obj, mode, individual_ids, base_sigs)}

      :error ->
        ab
    end
  end

  defp normalize_intrinsic_ability(ab, _oid, _obj, _mode, _individual_ids, _base_sigs), do: ab

  defp normalize_intrinsic_ability_id({tag, eff_key, idx}, oid, obj, mode, ind, base_sigs)
       when tag in [:granted_keyword, :granted_ability, :granted_keyword_trigger] do
    {tag, normalize_intrinsic_effect_key(eff_key, oid, obj, mode, ind, base_sigs), idx}
  end

  defp normalize_intrinsic_ability_id({tag, inner, idx}, oid, obj, mode, ind, base_sigs)
       when tag in [:granted_ability_keyword_trigger, :keyword_entry] do
    {tag, normalize_intrinsic_ability_id(inner, oid, obj, mode, ind, base_sigs), idx}
  end

  defp normalize_intrinsic_ability_id(id, _oid, _obj, _mode, _ind, _base_sigs), do: id

  defp normalize_intrinsic_effect_key({:kw_counter, oid, ckind}, oid, _obj, _mode, _ind, _sigs),
    do: {:kw_counter, :self, ckind}

  defp normalize_intrinsic_effect_key({:static, src_oid, ab_id}, oid, obj, mode, ind, base_sigs)
       when is_integer(src_oid) do
    cond do
      src_oid == oid ->
        {:static, :self, ab_id}

      MapSet.member?(ind, src_oid) ->
        {:static, {:individual, src_oid}, ab_id}

      mode == :attachment and src_oid == Map.get(obj, :attached_to) ->
        {:static, :host, ab_id}

      true ->
        case Map.get(base_sigs, src_oid) do
          nil -> {:static, {:individual, src_oid}, ab_id}
          sig -> {:static, {:grantor, sig}, ab_id}
        end
    end
  end

  defp normalize_intrinsic_effect_key(key, _oid, _obj, _mode, _ind, _sigs), do: key

  defp normalize_context_ability(ab, oid, obj, mode, grantors) when is_map(ab) do
    case Map.fetch(ab, :id) do
      {:ok, id} ->
        %{ab | id: normalize_context_ability_id(id, oid, obj, mode, grantors)}

      :error ->
        ab
    end
  end

  defp normalize_context_ability(ab, _oid, _obj, _mode, _grantors), do: ab

  defp normalize_context_ability_id({tag, eff_key, idx}, oid, obj, mode, grantors)
       when tag in [:granted_keyword, :granted_ability, :granted_keyword_trigger] do
    {tag, normalize_context_effect_key(eff_key, oid, obj, mode, grantors), idx}
  end

  defp normalize_context_ability_id({tag, inner, idx}, oid, obj, mode, grantors)
       when tag in [:granted_ability_keyword_trigger, :keyword_entry] do
    {tag, normalize_context_ability_id(inner, oid, obj, mode, grantors), idx}
  end

  defp normalize_context_ability_id(id, _oid, _obj, _mode, _grantors), do: id

  defp normalize_context_effect_key({:kw_counter, oid, ckind}, oid, _obj, _mode, _grantors),
    do: {:kw_counter, :self, ckind}

  defp normalize_context_effect_key({:static, src_oid, ab_id}, oid, _obj, _mode, grantors)
       when is_integer(src_oid) and is_map(grantors) do
    cond do
      src_oid == oid ->
        {:static, :self, ab_id}

      true ->
        case Map.get(grantors, src_oid) do
          {:attached, ^oid, att_key} ->
            {:static, {:attached, att_key}, ab_id}

          {:attached, _other_host, att_key} ->
            {:static, {:other_attached, att_key}, ab_id}

          {:peer, peer_sig} ->
            {:static, {:peer, peer_sig}, ab_id}

          _ ->
            {:static, {:individual, src_oid}, ab_id}
        end
    end
  end

  defp normalize_context_effect_key(key, _oid, _obj, _mode, _grantors), do: key

  defp propagate_attached_hosts(id_set, proj) do
    bf = Map.get(proj, :battlefield, [])
    do_propagate_attached_hosts(id_set, bf)
  end

  defp do_propagate_attached_hosts(id_set, bf) do
    next_set =
      Enum.reduce(bf, id_set, fn obj, acc ->
        case {Map.get(obj, :object_id), Map.get(obj, :attached_to)} do
          {oid, host_id} when is_integer(oid) and is_integer(host_id) ->
            if MapSet.member?(acc, oid), do: MapSet.put(acc, host_id), else: acc

          _ ->
            acc
        end
      end)

    if MapSet.size(next_set) == MapSet.size(id_set) do
      next_set
    else
      do_propagate_attached_hosts(next_set, bf)
    end
  end

  defp stack_referenced_object_ids(proj) do
    proj
    |> Map.get(:stack, [])
    |> Enum.flat_map(&extract_stack_item_object_ids/1)
  end

  defp extract_stack_item_object_ids(item) when is_map(item) do
    info =
      case Map.get(item, :stack_info) do
        map when is_map(map) -> map
        _ -> %{}
      end

    slot_targets =
      case Map.get(info, :targets_by_slot) do
        map when is_map(map) -> map |> Map.values() |> List.flatten()
        _ -> []
      end

    targets =
      List.wrap(Map.get(info, :targets, [])) ++
        List.wrap(Map.get(item, :targets, [])) ++
        slot_targets

    target_ids =
      Enum.flat_map(targets, fn
        %{object_id: oid} when is_integer(oid) -> [oid]
        {:object, oid} when is_integer(oid) -> [oid]
        _ -> []
      end)

    source_ids =
      case Map.get(info, :source) do
        %{object_id: oid} when is_integer(oid) -> [oid]
        {:object, oid} when is_integer(oid) -> [oid]
        oid when is_integer(oid) -> [oid]
        _ -> []
      end

    target_ids ++ source_ids
  end

  defp extract_stack_item_object_ids(_), do: []

  defp legal_action_key(:pass_priority, _by_id, _att), do: :pass_priority

  defp legal_action_key({kind, oid}, by_id, att) when kind in [:play_land, :cast_spell],
    do: legal_action_key({kind, oid, %{}}, by_id, att)

  defp legal_action_key({kind, oid, opts}, by_id, att) when kind in [:play_land, :cast_spell],
    do: {kind, object_equivalence_key(by_id[oid], oid, att), opts}

  defp legal_action_key({:activate_ability, oid, ab_id}, by_id, att) do
    obj = Map.get(by_id, oid)
    obj_key = object_equivalence_key(obj, oid, att)

    norm_ab_id =
      if match?({:individual, _}, obj_key) or is_nil(obj) do
        ab_id
      else
        normalize_context_ability_id(ab_id, oid, obj, :object, Map.get(att, :__grantors__))
      end

    {:activate_ability, obj_key, norm_ab_id}
  end

  defp legal_action_key({:special_action, oid, kind, opts}, by_id, att) do
    {:special_action, object_equivalence_key(Map.get(by_id, oid), oid, att), kind, opts}
  end

  defp legal_action_key(other, _by_id, _att), do: {:other, other}

  defp card_equivalence_key(%{object_id: oid} = card, _by_id, att),
    do: object_equivalence_key(card, oid, att)

  defp card_equivalence_key(oid, by_id, att) when is_integer(oid),
    do: object_equivalence_key(Map.get(by_id, oid), oid, att)

  defp card_equivalence_key(other, _by_id, _att), do: {:raw, other}

  defp append_copy_note(desc, 1, _act), do: desc

  defp append_copy_note(desc, count, {:activate_ability, _, _}),
    do: "#{desc} (#{count} identical copies)"

  defp append_copy_note(desc, count, _act), do: "#{desc} (#{count} copies in hand)"

  defp append_mana_cost_warnings(desc, _act, _by_id, nil, _life), do: desc

  defp append_mana_cost_warnings(desc, {:cast_spell, oid, opts}, by_id, profile, life) do
    if alt_cast_method?(opts) do
      desc
    else
      annotate_spell_mana_warnings(desc, Map.get(by_id, oid), profile, life)
    end
  end

  defp append_mana_cost_warnings(desc, {:cast_spell, oid}, by_id, profile, life) do
    annotate_spell_mana_warnings(desc, Map.get(by_id, oid), profile, life)
  end

  defp append_mana_cost_warnings(desc, _act, _by_id, _profile, _life), do: desc

  defp annotate_spell_mana_warnings(desc, %{mana_cost: cost} = obj, profile, life)
       when is_map(cost) do
    desc
    |> maybe_warn_sacrifice_mana(obj, cost, profile)
    |> maybe_warn_painland_life(cost, profile, life)
  end

  defp annotate_spell_mana_warnings(desc, _obj, _profile, _life), do: desc

  defp maybe_warn_sacrifice_mana(desc, obj, cost, %{regular_total: reg, sac: [_ | _]}) do
    if not has_any_cost_reduction?(obj) and min_mana_value(cost) > reg do
      desc <> " [requires sacrificing a mana source]"
    else
      desc
    end
  end

  defp maybe_warn_sacrifice_mana(desc, _obj, _cost, _profile), do: desc

  defp has_any_cost_reduction?(obj) do
    has_other_cost_reduction?(obj) or has_keyword?(obj, :convoke) or has_keyword?(obj, :delve)
  end

  defp maybe_warn_painland_life(desc, cost, %{free_by_color: free_map}, life)
       when is_integer(life) do
    pain = min_painland_damage(cost, free_map)

    cond do
      pain > 0 and life <= pain ->
        desc <> " [WARNING: requires #{pain} painland life — LETHAL at #{life} life!]"

      pain > 0 and life <= 5 ->
        desc <> " [costs #{pain} painland life at #{life} life]"

      true ->
        desc
    end
  end

  defp maybe_warn_painland_life(desc, _cost, _profile, _life), do: desc

  defp min_painland_damage(cost, free_map) do
    any_free = Map.get(free_map, "any", 0)

    raw_shortfall =
      Enum.reduce([:W, :U, :B, :R, :G], 0, fn color, acc ->
        needed = Map.get(cost, color, 0)
        free = Map.get(free_map, Atom.to_string(color), 0)
        acc + max(needed - free, 0)
      end)

    max(raw_shortfall - any_free, 0)
  end

  # --- Redundant Manland Re-Animation Pruning ---

  @side_effect_words ["whenever", "target", "counter", "draw", "damage", "life"]

  defp pending_stack_abilities(proj) do
    proj
    |> Map.get(:stack, [])
    |> Enum.reduce(MapSet.new(), fn obj, acc ->
      case Map.get(obj, :stack_info) do
        %{source: %{object_id: oid}, ability_id: ab_id}
        when is_integer(oid) and not is_nil(ab_id) ->
          MapSet.put(acc, {oid, ab_id})

        _ ->
          acc
      end
    end)
  end

  defp redundant_manland_animation?({:activate_ability, oid, ab_id}, by_id, stack_abilities, proj) do
    case Map.get(by_id, oid) do
      %{zone: :battlefield, types: types} = obj ->
        if :land in types and pure_self_animation?(obj, ab_id) do
          already_active? =
            :creature in types or MapSet.member?(stack_abilities, {oid, ab_id})

          stack_empty? = Map.get(proj, :stack, []) == []
          active_pid = Map.get(proj, :active_player_id)
          phase = Map.get(proj, :phase)
          step = Map.get(proj, :step) || phase
          sac_outlet? = becomes_artifact_with_sac_outlet?(obj, ab_id, by_id)

          opp_empty_main_or_end? =
            stack_empty? and active_pid != obj.controller_id and
              phase in [:precombat_main, :postcombat_main, :ending]

          own_post_attack_useless? =
            stack_empty? and active_pid == obj.controller_id and not sac_outlet? and
              step in [:declare_attackers, :declare_blockers, :postcombat_main, :end_step]

          tapped_useless? =
            Map.get(obj, :tapped?, false) and
              (opp_empty_main_or_end? or not sac_outlet?)

          ab_down =
            case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
              %{text: t} when is_binary(t) -> String.downcase(t)
              _ -> ""
            end

          # Animating a manland when you don't have enough OTHER mana (excluding
          # the manland itself) forces it to tap itself to pay its own activation
          # cost, turning it into a tapped creature that cannot attack or block.
          anim_cost_mv = parse_activation_mana_value(ab_down)
          avail = total_available_mana(proj, obj.controller_id)

          self_tap_useless? =
            not sac_outlet? and not Map.get(obj, :tapped?, false) and anim_cost_mv > 0 and
              avail >= anim_cost_mv and avail - 1 < anim_cost_mv and
              not String.contains?(ab_down, "untap")

          fresh_sick_useless? =
            not sac_outlet? and active_pid == obj.controller_id and
              Map.get(obj, :summoning_sick?, false) and
              not String.contains?(ab_down, "haste")

          already_active? or opp_empty_main_or_end? or own_post_attack_useless? or
            tapped_useless? or self_tap_useless? or fresh_sick_useless?
        else
          false
        end

      _ ->
        false
    end
  end

  defp redundant_manland_animation?(_action, _by_id, _stack_abilities, _proj), do: false

  defp parse_activation_mana_value(ab_down) when is_binary(ab_down) do
    cost_part =
      case String.split(ab_down, ":", parts: 2) do
        [c, _] -> c
        _ -> ""
      end

    Regex.scan(~r/\{([^}]+)\}/, cost_part)
    |> Enum.reduce(0, fn [_, sym], acc ->
      cond do
        sym in ["t", "q", "x", "y", "z"] -> acc
        Regex.match?(~r/^\d+$/, sym) -> acc + String.to_integer(sym)
        true -> acc + 1
      end
    end)
  end

  defp becomes_artifact_with_sac_outlet?(obj, ab_id, by_id) do
    ab_text =
      case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
        %{text: t} when is_binary(t) -> String.downcase(t)
        _ -> ""
      end

    String.contains?(ab_text, "artifact") and
      Enum.any?(Map.values(by_id), fn other ->
        other.controller_id == obj.controller_id and
          Enum.any?(Map.get(other, :abilities, []), fn ab ->
            String.contains?(String.downcase(ab[:text] || ""), "sacrifice an artifact")
          end)
      end)
  end

  defp pointless_nonbasic_land_destruction?({:activate_ability, oid, ab_id}, by_id, bf) do
    case Map.get(by_id, oid) do
      %{zone: :battlefield, controller_id: ctrl} = obj ->
        ab_text =
          case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
            %{text: t} when is_binary(t) -> String.downcase(t)
            _ -> ""
          end

        String.contains?(ab_text, "destroy target nonbasic land") and
          not Enum.any?(bf, fn perm ->
            perm.controller_id != ctrl and
              :land in Map.get(perm, :types, []) and
              :basic not in Map.get(perm, :supertypes, [])
          end)

      _ ->
        false
    end
  end

  defp pointless_nonbasic_land_destruction?(_act, _by_id, _bf), do: false

  defp pointless_self_counterspell?({:cast_spell, oid, _opts}, all_by_id, proj) do
    check_self_counterspell(Map.get(all_by_id, oid), proj)
  end

  defp pointless_self_counterspell?({:cast_spell, oid}, all_by_id, proj) do
    check_self_counterspell(Map.get(all_by_id, oid), proj)
  end

  defp pointless_self_counterspell?(_act, _all_by_id, _proj), do: false

  defp check_self_counterspell(%{controller_id: ctrl} = obj, proj) do
    pure_counterspell?(obj) and not has_opponent_spell_on_stack?(proj, ctrl)
  end

  defp check_self_counterspell(%{owner_id: owner} = obj, proj) do
    pure_counterspell?(obj) and not has_opponent_spell_on_stack?(proj, owner)
  end

  defp check_self_counterspell(_, _proj), do: false

  defp spell?(obj), do: Enum.any?(List.wrap(obj[:types]), &(&1 in [:instant, :sorcery]))

  defp pure_counterspell?(obj) do
    abs = Map.get(obj, :abilities, [])

    spell?(obj) and abs != [] and
      Enum.any?(abs, fn ab ->
        down = String.downcase(ab[:text] || "")
        String.contains?(down, "counter target") and String.contains?(down, "spell")
      end) and
      not Enum.any?(abs, fn ab ->
        down = String.downcase(ab[:text] || "")

        String.contains?(down, "choose one") or String.contains?(down, "choose two") or
          String.contains?(down, "destroy ") or String.contains?(down, "exile ") or
          String.contains?(down, "deals ") or String.contains?(down, "return target permanent")
      end)
  end

  defp has_opponent_spell_on_stack?(proj, caster_id) do
    proj
    |> Map.get(:stack, [])
    |> Enum.any?(fn item ->
      item.controller_id != caster_id and
        Map.get(item, :kind) != :ability and
        get_in(item, [:stack_info, :kind]) not in [:triggered, :activated] and
        not uncounterable_spell?(item)
    end)
  end

  defp uncounterable_spell?(item) do
    Enum.any?(Map.get(item, :abilities, []), fn ab ->
      String.contains?(String.downcase(to_string(Map.get(ab, :text, ""))), "can't be countered")
    end)
  end

  defp pointless_buff_aura_without_creatures?({:cast_spell, oid, _opts}, all_by_id, bf),
    do: check_buff_aura_without_creatures(Map.get(all_by_id, oid), bf)

  defp pointless_buff_aura_without_creatures?({:cast_spell, oid}, all_by_id, bf),
    do: check_buff_aura_without_creatures(Map.get(all_by_id, oid), bf)

  defp pointless_buff_aura_without_creatures?(_act, _all_by_id, _bf), do: false

  defp check_buff_aura_without_creatures(%{subtypes: subtypes} = obj, bf) do
    ctrl = Map.get(obj, :controller_id) || Map.get(obj, :owner_id)

    "Aura" in List.wrap(subtypes) and pure_buff_creature_aura?(obj) and
      not Enum.any?(bf, fn perm ->
        perm.controller_id == ctrl and :creature in Map.get(perm, :types, [])
      end)
  end

  defp check_buff_aura_without_creatures(_, _bf), do: false

  defp pure_buff_creature_aura?(obj) do
    text =
      obj
      |> Map.get(:abilities, [])
      |> Enum.map_join(" ", &to_string(Map.get(&1, :text, "")))
      |> String.downcase()

    String.contains?(text, "enchant creature") and
      String.contains?(text, "gets +") and
      not Enum.any?(
        [
          "gets -",
          "can't attack",
          "can't block",
          "doesn't untap",
          "control enchanted",
          "sacrifice",
          "damage",
          "loses all abilities"
        ],
        &String.contains?(text, &1)
      )
  end

  defp pointless_targeted_removal_without_opp_targets?({:cast_spell, oid, _opts}, all_by_id, bf),
    do: check_targeted_removal_without_opp_targets(Map.get(all_by_id, oid), bf)

  defp pointless_targeted_removal_without_opp_targets?({:cast_spell, oid}, all_by_id, bf),
    do: check_targeted_removal_without_opp_targets(Map.get(all_by_id, oid), bf)

  defp pointless_targeted_removal_without_opp_targets?(_act, _all_by_id, _bf), do: false

  defp check_targeted_removal_without_opp_targets(%{abilities: abs} = obj, bf)
       when is_list(abs) and abs != [] do
    ctrl = Map.get(obj, :controller_id) || Map.get(obj, :owner_id)
    text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

    pure_removal? =
      Enum.any?(
        ["destroy target ", "exile target ", "gets -", "can't attack", "can't block"],
        &String.contains?(text, &1)
      ) and
        not Enum.any?(
          [
            "choose one",
            "choose two",
            "draw",
            "gain",
            "scry",
            "any target",
            "player",
            "return ",
            "you control",
            "graveyard",
            "library",
            "spell"
          ],
          &String.contains?(text, &1)
        )

    etb_exile_enchantment? =
      :enchantment in List.wrap(Map.get(obj, :types, [])) and
        String.contains?(text, "when ") and
        String.contains?(text, "enters") and
        Regex.match?(~r/exile (?:another )?target nonland permanent/, text)

    cond do
      not spell?(obj) and "Aura" not in List.wrap(obj[:subtypes]) ->
        false

      etb_exile_enchantment? ->
        opp_perms = Enum.filter(bf, &(&1.controller_id != ctrl))
        not Enum.any?(opp_perms, &(:land not in Map.get(&1, :types, [])))

      pure_removal? ->
        opp_perms = Enum.filter(bf, &(&1.controller_id != ctrl))
        not opp_has_matching_removal_target?(text, opp_perms)

      true ->
        false
    end
  end

  defp check_targeted_removal_without_opp_targets(_, _bf), do: false

  defp opp_has_matching_removal_target?(text, opp_perms) do
    cond do
      String.contains?(text, "target creature or planeswalker") ->
        Enum.any?(opp_perms, &has_any_type?(&1, [:creature, :planeswalker]))

      String.contains?(text, "target creature or enchantment") ->
        Enum.any?(opp_perms, &has_any_type?(&1, [:creature, :enchantment]))

      String.contains?(text, "target artifact or enchantment") ->
        Enum.any?(opp_perms, &has_any_type?(&1, [:artifact, :enchantment]))

      String.contains?(text, "target nonland permanent") ->
        Enum.any?(opp_perms, &(:land not in Map.get(&1, :types, [])))

      String.contains?(text, "target permanent") ->
        opp_perms != []

      String.contains?(text, "target artifact") ->
        Enum.any?(opp_perms, &has_any_type?(&1, [:artifact]))

      String.contains?(text, "target enchantment") ->
        Enum.any?(opp_perms, &has_any_type?(&1, [:enchantment]))

      String.contains?(text, "target creature") or String.contains?(text, "enchant creature") ->
        Enum.any?(opp_perms, &has_any_type?(&1, [:creature]))

      true ->
        true
    end
  end

  defp has_any_type?(perm, wanted) do
    types = Map.get(perm, :types, [])
    Enum.any?(wanted, &(&1 in types))
  end

  defp pointless_empty_hand_discard?({:cast_spell, oid, _opts}, all_by_id, proj),
    do: check_empty_hand_discard(Map.get(all_by_id, oid), proj)

  defp pointless_empty_hand_discard?({:cast_spell, oid}, all_by_id, proj),
    do: check_empty_hand_discard(Map.get(all_by_id, oid), proj)

  defp pointless_empty_hand_discard?(_act, _all_by_id, _proj), do: false

  defp check_empty_hand_discard(%{abilities: abs} = obj, proj) when is_list(abs) and abs != [] do
    ctrl = Map.get(obj, :controller_id) || Map.get(obj, :owner_id)
    text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

    pure_hand_discard? =
      String.contains?(text, "reveals their hand") and
        (String.contains?(text, "discard") or String.contains?(text, "exile")) and
        not Enum.any?(["damage", "draw", "create ", "search "], &String.contains?(text, &1))

    if spell?(obj) and pure_hand_discard? do
      opp_id = Enum.find(Map.get(proj, :turn_order, []), &(&1 != ctrl))
      opp_hand = if opp_id, do: get_in(proj, [:players, opp_id, :hand]), else: nil

      opp_hand_count =
        case opp_hand do
          %{count: n} when is_integer(n) -> n
          list when is_list(list) -> length(list)
          _ -> 1
        end

      opp_hand_count == 0
    else
      false
    end
  end

  defp check_empty_hand_discard(_, _proj), do: false

  defp pointless_defensive_protection_instant?({:cast_spell, oid, _opts}, all_by_id, bf, proj),
    do: check_defensive_protection_instant(Map.get(all_by_id, oid), bf, proj)

  defp pointless_defensive_protection_instant?({:cast_spell, oid}, all_by_id, bf, proj),
    do: check_defensive_protection_instant(Map.get(all_by_id, oid), bf, proj)

  defp pointless_defensive_protection_instant?(_act, _all_by_id, _bf, _proj), do: false

  defp check_defensive_protection_instant(%{types: types, abilities: abs} = obj, bf, proj)
       when is_list(abs) and abs != [] do
    ctrl = Map.get(obj, :controller_id) || Map.get(obj, :owner_id)
    stack = Map.get(proj, :stack, [])
    phase = Map.get(proj, :phase)
    step = Map.get(proj, :step) || phase
    text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

    pure_defensive_instant? =
      :instant in List.wrap(types) and
        (String.contains?(text, "gains hexproof") or
           String.contains?(text, "gains indestructible") or
           String.contains?(text, "gains protection")) and
        not Regex.match?(~r/gets \+[1-9]/, text) and
        not Enum.any?(
          ["choose one", "choose two", "draw", "scry", "damage", "destroy", "exile", "counter "],
          &String.contains?(text, &1)
        )

    pure_defensive_instant? and
      no_destruction_danger?(stack, step, proj) and
      not controls_noncreature_cast_trigger?(bf, ctrl)
  end

  defp check_defensive_protection_instant(_, _bf, _proj), do: false

  defp pointless_instant_temp_pump_spell?({:cast_spell, oid, _opts}, all_by_id, bf, proj),
    do: check_instant_temp_pump_spell(Map.get(all_by_id, oid), bf, proj)

  defp pointless_instant_temp_pump_spell?({:cast_spell, oid}, all_by_id, bf, proj),
    do: check_instant_temp_pump_spell(Map.get(all_by_id, oid), bf, proj)

  defp pointless_instant_temp_pump_spell?(_act, _all_by_id, _bf, _proj), do: false

  defp check_instant_temp_pump_spell(%{types: types, abilities: abs} = obj, bf, proj)
       when is_list(abs) and abs != [] do
    ctrl = Map.get(obj, :controller_id) || Map.get(obj, :owner_id)
    stack = Map.get(proj, :stack, [])
    phase = Map.get(proj, :phase)
    active = Map.get(proj, :active_player_id)
    text = abs |> Enum.map_join(" ", &to_string(Map.get(&1, :text, ""))) |> String.downcase()

    pure_temp_pump? =
      :instant in List.wrap(types) and
        Regex.match?(~r/gets? \+\d+\/\+\d+/, text) and
        String.contains?(text, "until end of turn") and
        not Enum.any?(
          [
            "choose one",
            "choose two",
            "draw",
            "scry",
            "damage",
            "destroy",
            "exile",
            "counter ",
            "create ",
            "fight",
            "gain ",
            "lifelink"
          ],
          &String.contains?(text, &1)
        )

    if pure_temp_pump? and stack == [] and not controls_noncreature_cast_trigger?(bf, ctrl) do
      cond do
        phase in [:postcombat_main, :ending] ->
          true

        ctrl != active and phase == :precombat_main ->
          true

        ctrl == active and phase == :precombat_main ->
          not Enum.any?(bf, fn o ->
            o.controller_id == ctrl and :creature in List.wrap(Map.get(o, :types, [])) and
              not cannot_attack_this_turn?(o) and :defender not in Map.get(o, :keywords, [])
          end)

        true ->
          false
      end
    else
      false
    end
  end

  defp check_instant_temp_pump_spell(_, _bf, _proj), do: false

  defp controls_noncreature_cast_trigger?(bf, ctrl) do
    Enum.any?(bf, fn perm ->
      perm.controller_id == ctrl and
        (:prowess in Map.get(perm, :keywords, []) or
           Enum.any?(Map.get(perm, :abilities, []), fn ab ->
             d = String.downcase(to_string(Map.get(ab, :text, "")))

             String.contains?(d, "whenever you cast a noncreature") or
               String.contains?(d, "whenever you cast an instant") or
               String.contains?(d, "whenever you cast a spell")
           end))
    end)
  end

  defp pointless_opp_main_combat_ability?({:activate_ability, oid, ab_id}, by_id, bf, proj) do
    case Map.get(by_id, oid) do
      %{zone: :battlefield, controller_id: ctrl} = obj ->
        stack = Map.get(proj, :stack, [])
        phase = Map.get(proj, :phase)
        step = Map.get(proj, :step) || phase
        active = Map.get(proj, :active_player_id)

        cond do
          pure_regen_ability?(obj, ab_id) ->
            no_destruction_danger?(stack, step, proj)

          pure_phase_out_ability?(obj, ab_id) ->
            no_destruction_danger?(stack, step, proj) and not controls_board_wipe?(bf, ctrl)

          pure_temp_combat_pump?(obj, ab_id) ->
            (stack == [] or no_destruction_danger?(stack, step, proj)) and
              ((ctrl != active and phase in [:precombat_main, :postcombat_main, :ending]) or
                 (ctrl == active and phase in [:postcombat_main, :ending]) or
                 (ctrl == active and phase == :precombat_main and
                    self_only_pump?(obj, ab_id) and cannot_attack_this_turn?(obj)) or
                 (ctrl == active and phase == :precombat_main and stack == [] and
                    tap_self_only_subtype_pump?(obj, ab_id, bf, ctrl)))

          true ->
            false
        end

      _ ->
        false
    end
  end

  defp pointless_opp_main_combat_ability?(_act, _by_id, _bf, _proj), do: false

  defp pure_phase_out_ability?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)

        String.contains?(down, "phases out") and
          not Enum.any?(["target", "draw", "damage", "counter"], &String.contains?(down, &1))

      _ ->
        false
    end
  end

  defp controls_board_wipe?(bf, ctrl) do
    Enum.any?(bf, fn perm ->
      perm.controller_id == ctrl and
        Enum.any?(Map.get(perm, :abilities, []), fn ab ->
          down = String.downcase(to_string(Map.get(ab, :text, "")))
          String.contains?(down, "destroy all")
        end)
    end)
  end

  defp no_destruction_danger?([], step, proj) do
    not (step == :combat_damage or
           (step == :declare_blockers and combat_has_blocks?(Map.get(proj, :combat))))
  end

  defp no_destruction_danger?([top | _], _step, _proj) do
    kind = get_in(top, [:stack_info, :kind])
    types = Map.get(top, :types, [])

    text =
      String.downcase(
        to_string(
          get_in(top, [:stack_info, :rules_text]) || get_in(top, [:stack_info, :text]) || ""
        )
      )

    (:creature in types and kind not in [:activated, :triggered]) or
      (kind == :triggered and text != "" and
         not Enum.any?(
           [
             "destroy",
             "exile",
             "damage",
             "fight",
             "sacrifice",
             "gets -",
             "-1/-1",
             "return ",
             "bounce",
             "tap ",
             "lose"
           ],
           &String.contains?(text, &1)
         )) or
      (String.contains?(text, "create ") and
         not Enum.any?(["destroy", "damage", "fight", "sacrifice"], &String.contains?(text, &1)))
  end

  defp combat_has_blocks?(%{attackers: atks}) when is_list(atks) do
    Enum.any?(atks, fn a ->
      case a[:blocked_by] || a[:blockers] || [] do
        [_ | _] -> true
        _ -> false
      end
    end)
  end

  defp combat_has_blocks?(_), do: false

  defp pure_regen_ability?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)

        String.contains?(down, "regenerate ") and
          not String.contains?(down, "draw") and
          not String.contains?(down, "damage") and
          not String.contains?(down, "counter")

      _ ->
        false
    end
  end

  defp pure_temp_combat_pump?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)

        effect =
          case String.split(down, ":", parts: 2) do
            [_cost, eff] -> eff
            [eff] -> eff
          end

        String.contains?(effect, "gets +") and String.contains?(effect, "until end of turn") and
          not Enum.any?(["sacrifice", "discard"], &String.contains?(down, &1)) and
          not Enum.any?(
            ["draw", "damage", "gain", "loses", "counter", "destroy", "exile"],
            &String.contains?(effect, &1)
          )

      _ ->
        false
    end
  end

  defp self_only_pump?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)

        effect =
          case String.split(down, ":", parts: 2) do
            [_cost, eff] -> eff
            [eff] -> eff
          end

        not Regex.match?(
          ~r/\b(other|all|target|creatures you control|each (?:creature|other|permanent))\b/,
          effect
        )

      _ ->
        false
    end
  end

  defp cannot_attack_this_turn?(obj) do
    Map.get(obj, :tapped?, false) == true or
      (Map.get(obj, :summoning_sick?, false) == true and
         :haste not in Map.get(obj, :keywords, []))
  end

  # Prunes `{1}, {T}: Target <Subtype> creature gets +1/+1 until end of turn`
  # (e.g. Blinkmoth Nexus) on own precombat main when no OTHER creature of that
  # subtype exists, because tapping itself to pump itself prevents attacking.
  defp tap_self_only_subtype_pump?(obj, ab_id, bf, ctrl) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)

        case String.split(down, ":", parts: 2) do
          [cost, effect] ->
            if String.contains?(cost, "{t}") do
              case Regex.run(~r/target ([a-z]+) creature gets \+/, effect) do
                [_, subtype] when subtype not in ["attacking", "blocking", "other"] ->
                  not Enum.any?(bf, fn o ->
                    o.controller_id == ctrl and o.object_id != obj.object_id and
                      :creature in List.wrap(Map.get(o, :types, [])) and
                      Enum.any?(
                        Map.get(o, :subtypes, []),
                        &(String.downcase(to_string(&1)) == subtype)
                      )
                  end)

                _ ->
                  false
              end
            else
              false
            end

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp pure_self_animation?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = String.downcase(text)

        String.contains?(down, "becomes a") and
          String.contains?(down, "creature") and
          not Enum.any?(@side_effect_words, &String.contains?(down, &1))

      _ ->
        false
    end
  end

  # --- Redundant Equipment Re-Equip & Unpayable Unsure Cast Pruning ---

  defp redundant_equipment_reequip?({:activate_ability, oid, ab_id}, bf_by_id, bf) do
    case Map.get(bf_by_id, oid) do
      %{zone: :battlefield, attached_to: host_id, controller_id: ctrl} = obj
      when is_integer(host_id) ->
        equipment_obj?(obj) and equip_ability?(obj, ab_id) and
          not has_other_controlled_creature?(bf, ctrl, host_id)

      _ ->
        false
    end
  end

  defp redundant_equipment_reequip?(_action, _bf_by_id, _bf), do: false

  defp equipment_obj?(obj) do
    "Equipment" in Map.get(obj, :subtypes, [])
  end

  defp equip_ability?(obj, ab_id) do
    case Enum.find(Map.get(obj, :abilities, []), &(Map.get(&1, :id) == ab_id)) do
      %{text: text} when is_binary(text) ->
        down = text |> String.trim() |> String.downcase()

        down == "equip" or String.starts_with?(down, "equip ") or
          String.starts_with?(down, "equip—")

      _ ->
        false
    end
  end

  defp has_other_controlled_creature?(bf, ctrl, host_id) do
    Enum.any?(bf, fn obj ->
      obj.controller_id == ctrl and obj.object_id != host_id and
        :creature in Map.get(obj, :types, [])
    end)
  end

  @other_cost_reduction_keywords [:affinity, :improvise, :undaunted, :prototype]

  defp unpayable_unsure_cast?({:cast_spell, oid, opts}, by_id, budget) do
    not alt_cast_method?(opts) and obj_unpayable?(Map.get(by_id, oid), budget)
  end

  defp unpayable_unsure_cast?({:cast_spell, oid}, by_id, budget) do
    obj_unpayable?(Map.get(by_id, oid), budget)
  end

  defp unpayable_unsure_cast?(_action, _by_id, _budget), do: false

  defp alt_cast_method?(opts) when is_map(opts) do
    method = Map.get(opts, :using) || Map.get(opts, :method)
    method != nil and method != :normal
  end

  defp alt_cast_method?(opts) when is_list(opts) do
    method = Keyword.get(opts, :using) || Keyword.get(opts, :method)
    method != nil and method != :normal
  end

  defp alt_cast_method?(_), do: false

  defp obj_unpayable?(%{mana_cost: cost} = obj, budget) when is_map(cost) do
    cond do
      has_other_cost_reduction?(obj) ->
        false

      has_keyword?(obj, :convoke) ->
        min_mana_value(cost) > budget.avail + budget.untapped_creatures

      has_keyword?(obj, :delve) ->
        generic = Map.get(cost, :generic, 0)
        colored = min_mana_value(cost) - generic

        missing_colored_pips?(cost, budget.color_caps) or
          budget.avail < colored or
          min_mana_value(cost) > budget.avail + min(generic, budget.gy_count)

      true ->
        min_mana_value(cost) > budget.avail or missing_colored_pips?(cost, budget.color_caps)
    end
  end

  defp obj_unpayable?(_, _budget), do: false

  defp max_producible_by_color(profile, proj, pid) do
    base =
      Enum.reduce(Map.get(profile, :fixed, %{}), %{}, fn {sym, n}, acc ->
        Map.update(acc, String.trim_trailing(sym, "*"), n, &(&1 + n))
      end)

    with_flex =
      Enum.reduce(Map.get(profile, :flex, []), base, fn entry, acc ->
        entry
        |> String.split("/")
        |> Enum.map(&String.trim_trailing(&1, "*"))
        |> Enum.uniq()
        |> Enum.reduce(acc, fn sym, m -> Map.update(m, sym, 1, &(&1 + 1)) end)
      end)

    with_bonus =
      Enum.reduce(Map.get(profile, :bonus, []), with_flex, fn
        {_name, sym, amt}, acc ->
          Map.update(acc, String.trim_trailing(to_string(sym), "*"), amt, &(&1 + amt))

        {_label, amt}, acc when is_integer(amt) ->
          Map.update(acc, "any", amt, &(&1 + amt))

        _, acc ->
          acc
      end)

    sac_cap = estimate_sac_mana_upper_bound(proj, pid, Map.get(profile, :sac, []))

    # Supply counts sources, so use it as a floor, never add it to the
    # per-permanent estimates for multi-mana and sacrifice abilities.
    player = proj.players[pid]
    supply = player[:mana_supply] || %{}
    pool = player[:mana_pool] || %{}

    caps =
      Enum.reduce([:W, :U, :B, :R, :G], with_bonus, fn c, caps ->
        # A five-color source is already counted in both supply[c] and "any".
        floor = max((supply[c] || 0) + (pool[c] || 0) - Map.get(with_bonus, "any", 0), 0)
        Map.update(caps, Atom.to_string(c), floor, &max(&1, floor))
      end)

    Enum.reduce(Map.get(profile, :sac, []), caps, fn {_name, syms}, acc ->
      Enum.reduce(List.wrap(syms), acc, fn sym, m ->
        Map.update(m, String.trim_trailing(to_string(sym), "*"), sac_cap, &(&1 + sac_cap))
      end)
    end)
  end

  defp missing_colored_pips?(cost, caps) when is_map(cost) and is_map(caps) do
    any_n = Map.get(caps, "any", 0)

    Enum.any?([:W, :U, :B, :R, :G], fn c ->
      need = Map.get(cost, c, 0)
      is_integer(need) and need > 0 and Map.get(caps, Atom.to_string(c), 0) + any_n < need
    end)
  end

  defp missing_colored_pips?(_, _), do: false

  defp has_keyword?(obj, target) do
    Enum.any?(Map.get(obj, :keywords, []), fn
      ^target -> true
      {^target, _} -> true
      _ -> false
    end)
  end

  defp has_other_cost_reduction?(obj) do
    kws = Map.get(obj, :keywords, [])
    abs = Map.get(obj, :abilities, [])

    Enum.any?(kws, fn
      kw when is_atom(kw) -> kw in @other_cost_reduction_keywords
      {kw, _} when is_atom(kw) -> kw in @other_cost_reduction_keywords
      _ -> false
    end) or
      Enum.any?(abs, fn ab ->
        down = ab |> Map.get(:text, "") |> to_string() |> String.downcase()
        String.contains?(down, "less to cast") or String.contains?(down, "affinity for")
      end)
  end

  defp count_untapped_creatures(proj, player_id) do
    proj
    |> Map.get(:battlefield, [])
    |> Enum.count(fn obj ->
      obj.controller_id == player_id and
        not Map.get(obj, :tapped?, false) and
        :creature in Map.get(obj, :types, [])
    end)
  end

  defp min_mana_value(cost) when is_map(cost) do
    Enum.reduce(cost, 0, fn
      {:X, _}, acc -> acc
      {{:hybrid_2, _}, n}, acc when is_integer(n) -> acc + n
      {_k, n}, acc when is_integer(n) -> acc + n
      _, acc -> acc
    end)
  end
end
