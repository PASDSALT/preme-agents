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

  @doc """
  Removes redundant self-animation activations on lands that are already
  creatures or already have the exact same animation ability on the stack
  (e.g. stacking `Blinkmoth Nexus`'s `{1}` animate 3× in a row), and removes
  no-op Equipment `Equip` activations when the Equipment is already attached
  to the controller's only creature.

  Preserves any ability that mentions `whenever`, `target`, `counter`, `draw`,
  `damage`, or `life` so multi-trigger/targeted/value abilities are never pruned.
  """
  @spec prune_redundant_actions([term()], map()) :: [term()]
  def prune_redundant_actions(actions, proj) when is_list(actions) and is_map(proj) do
    bf = Map.get(proj, :battlefield, [])
    bf_by_id = Map.new(bf, &{&1.object_id, &1})
    stack_abilities = pending_stack_abilities(proj)

    Enum.reject(actions, fn act ->
      redundant_manland_animation?(act, bf_by_id, stack_abilities) or
        redundant_equipment_reequip?(act, bf_by_id, bf)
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
    by_id = StateFormatter.index_objects(proj)

    budget = %{
      avail: avail,
      untapped_creatures: count_untapped_creatures(proj, pid),
      gy_count: length(get_in(proj, [:players, pid, :graveyard]) || [])
    }

    Enum.reject(actions, fn act ->
      MapSet.member?(unsure_set, act) and unpayable_unsure_cast?(act, by_id, budget)
    end)
  end

  @doc """
  Returns total available mana for `pid`: untapped mana sources plus mana
  currently floating in `pid`'s mana pool.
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

    sources + pool_total
  end

  @doc """
  Deduplicates priority `actions` against `proj`, returning a list of
  `{representative_action, api_desc, pretty_desc}` tuples in deterministic order.
  """
  @spec dedup_legal_actions([term()], map(), (term(), map() -> String.t())) ::
          [{term(), String.t(), String.t()}]
  def dedup_legal_actions(actions, proj, pretty_fun) when is_list(actions) do
    by_id = StateFormatter.index_objects(proj)
    attached_map = attachments_by_host(proj)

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
      base_api = StateFormatter.describe_legal_action(rep, proj)

      api_desc =
        base_api
        |> append_copy_note(count, rep)
        |> append_mana_cost_warnings(rep, by_id, mana_profile, my_life)

      pretty = pretty_fun.(rep, proj)
      {rep, api_desc, pretty}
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
    attached_map = attachments_by_host(proj)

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
  Builds a map from battlefield host `object_id` to sorted names of attached
  permanents (Auras/Equipment), so an enchanted copy is never merged with an
  unenchanted copy.
  """
  @spec attachments_by_host(map()) :: %{optional(integer()) => [String.t()]}
  def attachments_by_host(proj) do
    proj
    |> Map.get(:battlefield, [])
    |> Enum.reduce(%{}, fn obj, acc ->
      case Map.get(obj, :attached_to) do
        host_id when is_integer(host_id) ->
          name = Map.get(obj, :name) || "Attachment"
          Map.update(acc, host_id, [name], &[name | &1])

        _ ->
          acc
      end
    end)
    |> Map.new(fn {host_id, names} -> {host_id, Enum.sort(names)} end)
  end

  @doc """
  Returns an equivalence key for a battlefield permanent or hand/library card,
  used to collapse symmetric copies in combat and card-pick deduplication.
  """
  @spec object_equivalence_key(map() | nil, integer() | term(), map()) :: term()
  def object_equivalence_key(nil, oid, _attached_map), do: {:unknown, oid}

  def object_equivalence_key(obj, oid, attached_map) when is_map(obj) do
    if Map.get(obj, :zone) == :battlefield do
      {
        :bf,
        Map.get(obj, :controller_id),
        Map.get(obj, :name),
        Map.get(obj, :power),
        Map.get(obj, :toughness),
        Map.get(obj, :tapped?, false),
        Map.get(obj, :summoning_sick?, false),
        Map.get(obj, :damage_marked, 0),
        Map.get(obj, :counters, %{}),
        Map.get(obj, :attached_to),
        Map.get(attached_map, oid, []),
        Map.get(obj, :keywords, [])
      }
    else
      {:card, Map.get(obj, :zone), Map.get(obj, :name), Map.get(obj, :mana_cost)}
    end
  end

  # --- Internal Key Construction ---

  defp legal_action_key(:pass_priority, _by_id, _att), do: :pass_priority

  defp legal_action_key({:play_land, oid}, by_id, _att) do
    {:play_land, object_name_or_id(by_id, oid), nil}
  end

  defp legal_action_key({:play_land, oid, opts}, by_id, _att) do
    {:play_land, object_name_or_id(by_id, oid), opts}
  end

  defp legal_action_key({:cast_spell, oid}, by_id, _att) do
    {:cast_spell, object_zone(by_id, oid), object_name_or_id(by_id, oid), :normal, []}
  end

  defp legal_action_key({:cast_spell, oid, opts}, by_id, _att) when is_map(opts) do
    method = Map.get(opts, :using) || Map.get(opts, :method) || :normal
    extra = Map.get(opts, :extra, [])
    {:cast_spell, object_zone(by_id, oid), object_name_or_id(by_id, oid), method, extra}
  end

  defp legal_action_key({:cast_spell, oid, opts}, by_id, _att) do
    {:cast_spell, object_zone(by_id, oid), object_name_or_id(by_id, oid), opts}
  end

  defp legal_action_key({:activate_ability, oid, ab_id}, by_id, att) do
    {:activate_ability, object_equivalence_key(Map.get(by_id, oid), oid, att), ab_id}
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

  defp object_zone(by_id, oid) do
    case Map.get(by_id, oid) do
      %{zone: z} -> z
      _ -> nil
    end
  end

  defp object_name_or_id(by_id, oid) do
    case Map.get(by_id, oid) do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> {:oid, oid}
    end
  end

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

  defp redundant_manland_animation?({:activate_ability, oid, ab_id}, by_id, stack_abilities) do
    case Map.get(by_id, oid) do
      %{zone: :battlefield, types: types} = obj ->
        :land in types and
          (:creature in types or MapSet.member?(stack_abilities, {oid, ab_id})) and
          pure_self_animation?(obj, ab_id)

      _ ->
        false
    end
  end

  defp redundant_manland_animation?(_action, _by_id, _stack_abilities), do: false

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

        budget.avail < colored or
          min_mana_value(cost) > budget.avail + min(generic, budget.gy_count)

      true ->
        min_mana_value(cost) > budget.avail
    end
  end

  defp obj_unpayable?(_, _budget), do: false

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
