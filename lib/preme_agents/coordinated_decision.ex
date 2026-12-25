defmodule PremeAgents.CoordinatedDecision do
  @moduledoc """
  Coordinates multi-part Magic decisions that previously suffered from
  independent parallel evaluation:

    * **Declare Attackers** — enumerates unique symmetric attack squads in one
      joint `choice` call when combinations `<= 16`, or falls back to
      sequentially conditioned per-creature choices on huge boards.
    * **Declare Blockers** — enumerates joint plans from the live engine
      offer, switching to sequential legal completions on large boards.
    * **Scry / Surveil (2–3 cards)** — enumerates all unique coordinated
      top/bottom (or top/graveyard) ordered plans in a single `choice` call.
    * **Top-of-Library Ordering (2–3 cards)** — enumerates exact top-to-bottom
      permutations in a single `choice` call.
  """

  alias Preme.Playtest.StateFormatter
  alias PremeAgents.ActionDedup
  alias PremeAgents.ModelContext

  @max_joint_options 20

  @color_map %{
    "white" => :white,
    "blue" => :blue,
    "black" => :black,
    "red" => :red,
    "green" => :green
  }

  # --- Coordinated Attackers ---

  @doc """
  Plans an attacker declaration for `candidates` and `valid_targets`.

  Returns:
    * `{:joint, items}` where each item is `{assignments_map, api_desc, pretty_desc}`
    * `{:sequential, ordered_candidates}` when unique squads exceed `#{@max_joint_options}`
      or multiple attack targets exist.
  """
  @spec plan_attackers(map(), [integer()], [term()], (term(), map() -> String.t()), keyword()) ::
          {:joint, [{map(), String.t(), String.t()}]} | {:sequential, [integer()]}
  def plan_attackers(proj, candidates, valid_targets, target_desc_fun, opts \\ [])

  def plan_attackers(proj, candidates, [only_target], target_desc_fun, opts) do
    by_id = StateFormatter.index_objects(proj)
    attached = ActionDedup.equivalence_context(proj, combat_individuals?: false)
    groups = group_symmetric_ids(candidates, by_id, attached)
    total_combos = Enum.reduce(groups, 1, fn ids, acc -> acc * (length(ids) + 1) end)

    if total_combos <= @max_joint_options do
      target_desc = target_desc_fun.(only_target, proj)
      all_count = length(candidates)
      ambig = ambiguous_stat_names(candidates, by_id)

      atk_ctx =
        if Keyword.get(opts, :tactical_hints?, true),
          do:
            build_attack_tactical_ctx(
              proj,
              candidates,
              only_target,
              by_id,
              Keyword.get(opts, :crackback_hint?, false)
            ),
          else: nil

      items =
        groups
        |> cartesian_counts()
        |> Enum.map(fn chosen_ids ->
          assignments = Map.new(chosen_ids, &{&1, only_target})

          {api, pretty} =
            format_attack_plan(chosen_ids, all_count, target_desc, by_id, ambig, atk_ctx)

          {assignments, api, pretty}
        end)

      {:joint, items}
    else
      {:sequential, sort_creatures_strongest_first(candidates, by_id)}
    end
  end

  def plan_attackers(proj, candidates, valid_targets, target_desc_fun, opts)
      when is_list(valid_targets) and length(valid_targets) >= 2 do
    by_id = StateFormatter.index_objects(proj)
    attached = ActionDedup.equivalence_context(proj, combat_individuals?: false)
    groups = group_symmetric_ids(candidates, by_id, attached)
    choices_per_creature = length(valid_targets) + 1

    total_combos =
      Enum.reduce(groups, 1, fn ids, acc ->
        acc * combinations_with_replacement_count(choices_per_creature, length(ids))
      end)

    if total_combos <= @max_joint_options do
      ambig = ambiguous_stat_names(candidates, by_id)

      atk_ctx =
        if Keyword.get(opts, :tactical_hints?, true),
          do:
            build_attack_tactical_ctx(
              proj,
              candidates,
              nil,
              by_id,
              Keyword.get(opts, :crackback_hint?, false)
            ),
          else: nil

      items =
        groups
        |> enumerate_multi_target_attacks(valid_targets)
        |> Enum.map(fn assignments ->
          {api, pretty} =
            format_multi_target_attack_plan(
              assignments,
              valid_targets,
              target_desc_fun,
              proj,
              by_id,
              ambig,
              atk_ctx
            )

          {assignments, api, pretty}
        end)

      {:joint, items}
    else
      {:sequential, sort_creatures_strongest_first(candidates, by_id)}
    end
  end

  def plan_attackers(proj, candidates, _valid_targets, _target_desc_fun, _opts) do
    by_id = StateFormatter.index_objects(proj)
    {:sequential, sort_creatures_strongest_first(candidates, by_id)}
  end

  defp enumerate_multi_target_attacks(groups, valid_targets) do
    choices = [nil | valid_targets]

    Enum.reduce(groups, [%{}], fn group, acc_plans ->
      group_multisets = multiset_choices(choices, length(group))

      for plan <- acc_plans, chosen_targets <- group_multisets do
        group
        |> Enum.zip(chosen_targets)
        |> Enum.reduce(plan, fn
          {_aid, nil}, p -> p
          {aid, tgt}, p -> Map.put(p, aid, tgt)
        end)
      end
    end)
  end

  defp format_multi_target_attack_plan(
         assignments,
         _valid_targets,
         _target_desc_fun,
         _proj,
         _by_id,
         _ambig,
         _atk_ctx
       )
       when map_size(assignments) == 0 do
    {"Do not attack (hold all creatures back to block)", "Hold back all"}
  end

  defp format_multi_target_attack_plan(
         assignments,
         valid_targets,
         target_desc_fun,
         proj,
         by_id,
         ambig,
         atk_ctx
       ) do
    by_tgt =
      Enum.group_by(assignments, fn {_aid, tgt} -> tgt end, fn {aid, _tgt} -> aid end)

    parts =
      valid_targets
      |> Enum.filter(&Map.has_key?(by_tgt, &1))
      |> Enum.map(fn tgt ->
        aids = Map.fetch!(by_tgt, tgt)
        objs = Enum.map(aids, &{&1, Map.get(by_id, &1)})
        pwr = Enum.reduce(objs, 0, fn {_id, o}, acc -> acc + creature_power(o) end)

        api_names =
          Enum.map_join(objs, ", ", fn {id, o} -> StateFormatter.short_obj_label(o, id) end)

        pretty_names = format_compact_names(objs, ambig)
        tgt_api = target_desc_fun.(tgt, proj)
        tgt_pretty = short_attack_target_name(tgt, by_id)
        {"#{api_names} -> #{tgt_api} (#{pwr} power)", "#{pretty_names} → #{tgt_pretty}"}
      end)

    player_pwr =
      assignments
      |> Enum.filter(fn {_aid, tgt} -> match?({:player, _}, tgt) end)
      |> Enum.reduce(0, fn {aid, _}, acc -> acc + creature_power(Map.get(by_id, aid)) end)

    player_aids =
      assignments
      |> Enum.filter(fn {_aid, tgt} -> match?({:player, _}, tgt) end)
      |> Enum.map(&elem(&1, 0))

    pw_kill_note = format_planeswalker_kill_note(by_tgt, by_id, atk_ctx)

    suffix =
      format_attack_tactical_suffix(
        Map.keys(assignments),
        player_aids,
        player_pwr,
        by_id,
        atk_ctx
      ) <>
        pw_kill_note

    api = "Attack: " <> Enum.map_join(parts, "; ", &elem(&1, 0)) <> suffix
    pretty = "Attack: " <> Enum.map_join(parts, ", ", &elem(&1, 1))
    {api, pretty}
  end

  defp short_attack_target_name({:player, pid}, _by_id), do: to_string(pid)

  defp short_attack_target_name({:object, oid}, by_id),
    do: short_creature_name(Map.get(by_id, oid), oid)

  defp short_attack_target_name(other, _by_id), do: inspect(other)

  defp format_attack_plan([], _all_count, _target_desc, _by_id, _ambig, _atk_ctx) do
    {"Do not attack (hold all creatures back to block)", "Hold back all"}
  end

  defp format_attack_plan(chosen_ids, all_count, target_desc, by_id, ambig, atk_ctx) do
    objs = Enum.map(chosen_ids, &{&1, Map.get(by_id, &1)})
    total_power = Enum.reduce(objs, 0, fn {_id, o}, acc -> acc + creature_power(o) end)

    api_names =
      Enum.map_join(objs, ", ", fn {id, o} -> StateFormatter.short_obj_label(o, id) end)

    pretty_names = format_compact_names(objs, ambig)
    player_pwr = if atk_ctx && atk_ctx.player_target?, do: total_power, else: 0
    player_aids = if atk_ctx && atk_ctx.player_target?, do: chosen_ids, else: []
    suffix = format_attack_tactical_suffix(chosen_ids, player_aids, player_pwr, by_id, atk_ctx)

    api =
      "Attack #{target_desc} with #{api_names} (#{total_power} total power)#{suffix}"

    pretty =
      cond do
        length(chosen_ids) == all_count and all_count > 1 ->
          "Attack all #{all_count} (#{total_power} power)"

        length(chosen_ids) == 1 ->
          "Attack with #{pretty_names}"

        true ->
          "Attack: #{pretty_names} (#{total_power} power)"
      end

    {api, pretty}
  end

  # --- Coordinated Blockers ---

  @doc """
  Plans a blocker declaration for `candidates` facing `attackers`.

  Pass the engine's combat offer in `:offer` for live decisions. The result
  is `{:auto, plan}` for one completion, `{:joint, items}` for up to
  #{@max_joint_options} completions or `{:sequential, offer}` for larger boards.
  Without an offer this only estimates combat from visible cards and cannot
  account for state-dependent restrictions such as landwalk.
  """
  @spec plan_blockers(map(), [integer()], [integer()], keyword()) ::
          {:auto, map()}
          | {:joint, [{map(), String.t(), String.t()}]}
          | {:sequential, map() | [{integer(), [integer()]}]}
  def plan_blockers(proj, candidates, attackers, opts \\ []) do
    case opts[:offer] do
      nil -> estimate_blockers(proj, candidates, attackers, opts)
      offer -> plan_offered_blocks(proj, offer, opts)
    end
  end

  defp plan_offered_blocks(proj, offer, opts) do
    plans = block_completions(offer, offer.candidates, %{}) |> Enum.take(@max_joint_options + 1)

    case plans do
      [only] ->
        {:auto, only}

      many when length(many) > @max_joint_options ->
        {:sequential, offer}

      _ ->
        by_id = StateFormatter.index_objects(proj)
        life = build_block_life_ctx(proj, offer.attackers, by_id)

        items =
          Enum.map(plans, fn plan ->
            {api, label} =
              format_block_plan(
                plan,
                offer.attackers,
                by_id,
                life,
                Keyword.get(opts, :combat_math?, true)
              )

            {plan, api, label}
          end)

        {:joint, items}
    end
  end

  # A skipped blocker must stay in the prefix or the engine can use it later
  # to complete a menace block that the player already declined.
  defp block_completions(_, [], partial), do: [Map.reject(partial, fn {_, v} -> v == :skip end)]

  defp block_completions(offer, [bid | rest], partial) do
    Preme.Combat.legal_next_assignments(offer, partial, bid)
    |> Stream.flat_map(&block_completions(offer, rest, Map.put(partial, bid, &1)))
  end

  # Projection-only estimates for callers without a live prompt.
  defp estimate_blockers(proj, candidates, attackers, opts) do
    by_id = StateFormatter.index_objects(proj)
    attached = ActionDedup.equivalence_context(proj, combat_individuals?: false)

    raw_pairs =
      candidates
      |> Enum.map(fn bid ->
        b_obj = Map.get(by_id, bid)

        legal_atks =
          Enum.filter(attackers, fn aid ->
            legal_block?(b_obj, Map.get(by_id, aid))
          end)

        {bid, legal_atks}
      end)
      |> Enum.reject(fn {_bid, atks} -> atks == [] end)

    # Filter out :menace attackers that fewer than 2 blockers can legally block
    unblockable_menace =
      attackers
      |> Enum.filter(fn aid ->
        menace?(Map.get(by_id, aid)) and
          Enum.count(raw_pairs, fn {_bid, atks} -> aid in atks end) < 2
      end)
      |> MapSet.new()

    legal_pairs =
      raw_pairs
      |> Enum.map(fn {bid, atks} ->
        {bid, Enum.reject(atks, &MapSet.member?(unblockable_menace, &1))}
      end)
      |> Enum.reject(fn {_bid, atks} -> atks == [] end)

    if legal_pairs == [] do
      {:auto, %{}}
    else
      build_blocker_strategy(proj, legal_pairs, attackers, by_id, attached, opts)
    end
  end

  @doc """
  Removes any lone blocker assigned to a `:menace` attacker so sequential
  fallback assignments always obey MTG menace blocking rules.
  """
  @spec sanitize_menace_blocks(map(), map()) :: map()
  def sanitize_menace_blocks(assignments, by_id) when is_map(assignments) do
    counts_by_atk =
      Enum.reduce(assignments, %{}, fn {_bid, [aid]}, acc ->
        Map.update(acc, aid, 1, &(&1 + 1))
      end)

    assignments
    |> Enum.reject(fn {_bid, [aid]} ->
      menace?(Map.get(by_id, aid)) and Map.get(counts_by_atk, aid, 0) < 2
    end)
    |> Map.new()
  end

  defp menace?(nil), do: false
  defp menace?(obj), do: :menace in Map.get(obj, :keywords, [])

  defp menace_valid_plan?(assignments, by_id) do
    counts =
      Enum.reduce(assignments, %{}, fn {_bid, [aid]}, acc ->
        Map.update(acc, aid, 1, &(&1 + 1))
      end)

    not Enum.any?(counts, fn {aid, n} -> menace?(Map.get(by_id, aid)) and n == 1 end)
  end

  # Prunes strictly dominated multi-blocks on non-menace, non-trample attackers
  # where dropping a blocker still kills the attacker and loses strictly fewer
  # blockers (e.g. double-blocking a 2/1 with two 1/1 tokens).
  defp dominated_overblock_plan?(assignments, by_id) do
    by_atk =
      Enum.reduce(assignments, %{}, fn {bid, [aid]}, acc ->
        Map.update(acc, aid, [bid], &[bid | &1])
      end)

    Enum.any?(by_atk, fn {aid, bids} ->
      if length(bids) >= 2 do
        atk = Map.get(by_id, aid)
        a_kws = Map.get(atk || %{}, :keywords, [])
        blockers = bids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)

        has_ll? = Enum.any?(blockers, &(:lifelink in Map.get(&1, :keywords, [])))

        if atk != nil and not menace?(atk) and :trample not in a_kws and not has_ll? and
             length(blockers) >= 2 do
          {full_dies?, full_dead} = simulate_combat_outcome(atk, blockers)

          full_dies? and
            Enum.any?(0..(length(blockers) - 1), fn idx ->
              sub = List.delete_at(blockers, idx)
              {sub_dies?, sub_dead} = simulate_combat_outcome(atk, sub)
              sub_dies? and sub_dead <= full_dead
            end)
        else
          false
        end
      else
        false
      end
    end)
  end

  defp build_blocker_strategy(proj, legal_pairs, attackers, by_id, attached, opts) do
    legal_by_bid = Map.new(legal_pairs)
    eligible_bids = Enum.map(legal_pairs, &elem(&1, 0))
    groups = group_symmetric_blockers(eligible_bids, legal_by_bid, by_id, attached)
    total_combos = count_blocker_combos(groups, legal_by_bid)
    combat_math? = Keyword.get(opts, :combat_math?, true)

    if total_combos <= 96 do
      deduped_plans =
        groups
        |> enumerate_blocker_assignments(legal_by_bid)
        |> Enum.filter(&menace_valid_plan?(&1, by_id))
        |> Enum.reject(&dominated_overblock_plan?(&1, by_id))
        |> dedup_by_signature(&canonical_block_signature(&1, attackers, by_id, attached))

      if length(deduped_plans) <= @max_joint_options do
        life_ctx = build_block_life_ctx(proj, attackers, by_id)

        items =
          Enum.map(deduped_plans, fn assignments ->
            {api, pretty} =
              format_block_plan(assignments, attackers, by_id, life_ctx, combat_math?)

            {assignments, api, pretty}
          end)

        {:joint, items}
      else
        ordered =
          legal_pairs
          |> Enum.sort_by(fn {bid, _} -> -creature_stat_rank(Map.get(by_id, bid)) end)

        {:sequential, ordered}
      end
    else
      ordered =
        legal_pairs
        |> Enum.sort_by(fn {bid, _} -> -creature_stat_rank(Map.get(by_id, bid)) end)

      {:sequential, ordered}
    end
  end

  defp build_block_life_ctx(proj, attackers, by_id) do
    viewer = Map.get(proj, :viewer_id)
    my_life = get_in(proj, [:players, viewer, :life])

    player_attackers =
      case get_in(proj, [:combat, :attackers]) do
        list when is_list(list) and list != [] ->
          list
          |> Enum.filter(&attacking_player?(&1, viewer))
          |> MapSet.new(&(Map.get(&1, :attacker_id) || Map.get(&1, :object_id)))

        _ ->
          MapSet.new(attackers)
      end

    no_block_player_dmg =
      attackers
      |> Enum.filter(&MapSet.member?(player_attackers, &1))
      |> Enum.reduce(0, fn aid, acc -> acc + unblocked_combat_damage(Map.get(by_id, aid)) end)

    %{
      my_life: my_life,
      player_attackers: player_attackers,
      no_block_lethal?: is_integer(my_life) and my_life > 0 and no_block_player_dmg >= my_life
    }
  end

  defp attacking_player?(atk, viewer) do
    tgt = Map.get(atk, :defending) || Map.get(atk, :target)

    case tgt do
      %{kind: :player, player_id: ^viewer} -> true
      {:player, ^viewer} -> true
      ^viewer -> true
      nil -> true
      _ -> false
    end
  end

  defp canonical_block_signature(assignments, attackers, by_id, attached) do
    by_atk =
      Enum.reduce(assignments, %{}, fn {bid, [aid]}, acc ->
        b_key = ActionDedup.object_equivalence_key(Map.get(by_id, bid), bid, attached)
        Map.update(acc, aid, [b_key], &[b_key | &1])
      end)

    attackers
    |> Enum.map(fn aid ->
      a_key = ActionDedup.object_equivalence_key(Map.get(by_id, aid), aid, attached)
      b_keys = by_atk |> Map.get(aid, []) |> Enum.sort()
      {a_key, b_keys}
    end)
    |> Enum.sort()
  end

  defp group_symmetric_blockers(bids, legal_by_bid, by_id, attached) do
    {map, order_rev} =
      Enum.reduce(bids, {%{}, []}, fn bid, {acc, order} ->
        key =
          {ActionDedup.object_equivalence_key(Map.get(by_id, bid), bid, attached),
           Map.fetch!(legal_by_bid, bid)}

        if Map.has_key?(acc, key) do
          {Map.update!(acc, key, &(&1 ++ [bid])), order}
        else
          {Map.put(acc, key, [bid]), [key | order]}
        end
      end)

    order_rev |> Enum.reverse() |> Enum.map(&Map.fetch!(map, &1))
  end

  defp count_blocker_combos(groups, legal_by_bid) do
    Enum.reduce(groups, 1, fn [first | _] = group, acc ->
      k = length(group)
      m = length(Map.fetch!(legal_by_bid, first)) + 1
      acc * combinations_with_replacement_count(m, k)
    end)
  end

  defp combinations_with_replacement_count(m, k), do: binomial(m + k - 1, k)

  defp binomial(_n, 0), do: 1
  defp binomial(n, k) when k > n, do: 0

  defp binomial(n, k) do
    k = min(k, n - k)
    Enum.reduce(1..k, 1, fn i, acc -> div(acc * (n - k + i), i) end)
  end

  defp enumerate_blocker_assignments(groups, legal_by_bid) do
    Enum.reduce(groups, [%{}], fn [first | _] = group, acc_plans ->
      choices = [nil | Map.fetch!(legal_by_bid, first)]
      group_multisets = multiset_choices(choices, length(group))

      for plan <- acc_plans, chosen_targets <- group_multisets do
        apply_group_blocks(plan, group, chosen_targets)
      end
    end)
  end

  defp apply_group_blocks(plan, group, chosen_targets) do
    group
    |> Enum.zip(chosen_targets)
    |> Enum.reduce(plan, fn
      {_bid, nil}, p -> p
      {bid, aid}, p -> Map.put(p, bid, [aid])
    end)
  end

  defp multiset_choices(_choices, 0), do: [[]]
  defp multiset_choices([], _k), do: []

  defp multiset_choices([head | tail] = choices, k) do
    with_head = for rest <- multiset_choices(choices, k - 1), do: [head | rest]
    without_head = multiset_choices(tail, k)
    with_head ++ without_head
  end

  defp format_block_plan(assignments, attackers, by_id, life_ctx, _combat_math?)
       when map_size(assignments) == 0 do
    dmg =
      Enum.reduce(attackers, 0, fn aid, acc ->
        acc + unblocked_combat_damage(Map.get(by_id, aid))
      end)

    player_dmg =
      attackers
      |> Enum.filter(&MapSet.member?(life_ctx.player_attackers, &1))
      |> Enum.reduce(0, fn aid, acc -> acc + unblocked_combat_damage(Map.get(by_id, aid)) end)

    lethal_suffix = format_lethal_suffix(player_dmg, life_ctx)

    {"Do not block any attacker (take #{dmg} combat damage#{lethal_suffix})",
     "No blocks (take #{dmg})"}
  end

  defp format_block_plan(assignments, attackers, by_id, life_ctx, combat_math?) do
    by_atk =
      for {bid, aids} <- assignments, aid <- aids, reduce: %{} do
        acc -> Map.update(acc, aid, [bid], &(&1 ++ [bid]))
      end

    blocked_parts =
      attackers
      |> Enum.filter(&Map.has_key?(by_atk, &1))
      |> Enum.map(fn aid ->
        bids = Map.fetch!(by_atk, aid)
        a_obj = Map.get(by_id, aid)
        a_api = StateFormatter.short_obj_label(a_obj, aid)
        a_short = short_creature_name(a_obj, aid)

        b_api =
          Enum.map_join(bids, " + ", &StateFormatter.short_obj_label(Map.get(by_id, &1), &1))

        b_short = Enum.map_join(bids, " + ", &short_creature_name(Map.get(by_id, &1), &1))

        outcome_tag =
          if combat_math? do
            format_combat_trade_tag(a_obj, Enum.map(bids, &Map.get(by_id, &1)))
          else
            if length(bids) > 1, do: " [double-block]", else: ""
          end

        {"#{b_api} blocks #{a_api}#{outcome_tag}", "#{b_short} → #{a_short}"}
      end)

    unblocked_dmg =
      attackers
      |> Enum.reject(&Map.has_key?(by_atk, &1))
      |> Enum.reduce(0, fn aid, acc -> acc + unblocked_combat_damage(Map.get(by_id, aid)) end)

    trample_dmg =
      attackers
      |> Enum.filter(&Map.has_key?(by_atk, &1))
      |> Enum.reduce(0, fn aid, acc ->
        acc + estimate_trample_overflow(Map.get(by_id, aid), Map.fetch!(by_atk, aid), by_id)
      end)

    player_dmg =
      attackers
      |> Enum.filter(&MapSet.member?(life_ctx.player_attackers, &1))
      |> Enum.reduce(0, fn aid, acc ->
        case Map.get(by_atk, aid) do
          nil -> acc + unblocked_combat_damage(Map.get(by_id, aid))
          bids -> acc + estimate_trample_overflow(Map.get(by_id, aid), bids, by_id)
        end
      end)

    api_blocks = Enum.map_join(blocked_parts, "; ", &elem(&1, 0))
    pretty_blocks = Enum.map_join(blocked_parts, ", ", &elem(&1, 1))

    lifelink_gain = estimate_blocker_lifelink_gain(by_atk, by_id)

    rem_note =
      format_block_damage_note(unblocked_dmg, trample_dmg, player_dmg, lifelink_gain, life_ctx)

    {api_blocks <> rem_note, pretty_blocks}
  end

  defp estimate_blocker_lifelink_gain(by_atk, by_id) do
    Enum.reduce(by_atk, 0, fn {aid, bids}, acc ->
      atk = Map.get(by_id, aid)
      blockers = bids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)

      a_kws = Map.get(atk || %{}, :keywords, [])
      a_fs? = :first_strike in a_kws or :double_strike in a_kws
      a_pwr = creature_power(atk)
      a_dt? = :deathtouch in a_kws

      {surviving_after_fs, _} =
        if a_fs?,
          do: assign_attacker_damage_to_blockers(a_pwr, a_dt?, blockers),
          else: {blockers, 0}

      surv_ids = MapSet.new(surviving_after_fs, & &1.object_id)

      Enum.reduce(blockers, acc, fn b, sum ->
        b_kws = Map.get(b, :keywords, [])

        if :lifelink in b_kws and creature_power(b) > 0 do
          b_fs? = :first_strike in b_kws or :double_strike in b_kws
          deals_fs? = b_fs?

          deals_reg? =
            MapSet.member?(surv_ids, b.object_id) and
              (:first_strike not in b_kws or :double_strike in b_kws)

          hits = if(deals_fs?, do: 1, else: 0) + if deals_reg?, do: 1, else: 0
          sum + hits * creature_power(b)
        else
          sum
        end
      end)
    end)
  end

  defp unblocked_combat_damage(nil), do: 0

  defp unblocked_combat_damage(atk) do
    pwr = creature_power(atk)
    if :double_strike in Map.get(atk, :keywords, []), do: pwr * 2, else: pwr
  end

  defp format_combat_trade_tag(nil, _blockers), do: ""

  defp format_combat_trade_tag(atk, blockers) do
    blockers = Enum.reject(blockers, &is_nil/1)

    if blockers == [] do
      ""
    else
      {atk_dies?, dead_blockers} = simulate_combat_outcome(atk, blockers)
      n = length(blockers)

      cond do
        atk_dies? and dead_blockers == 0 ->
          " [FREE KILL — yours survives]"

        atk_dies? and n == 1 and dead_blockers == 1 ->
          " [trades 1-for-1]"

        atk_dies? ->
          " [kills attacker, loses #{dead_blockers} of #{n}]"

        dead_blockers == 0 ->
          " [bounce — both survive]"

        true ->
          ind_note =
            if :indestructible in Map.get(atk, :keywords, []), do: " (indestructible)", else: ""

          " [CHUMP — loses #{dead_blockers}, attacker survives#{ind_note}]"
      end
    end
  end

  defp simulate_combat_outcome(atk, blockers) do
    a_kws = Map.get(atk, :keywords, [])
    a_pwr = creature_power(atk)
    a_fs? = :first_strike in a_kws or :double_strike in a_kws
    a_reg? = :first_strike not in a_kws or :double_strike in a_kws
    a_dt? = :deathtouch in a_kws
    a_ind? = :indestructible in a_kws
    a_rem_t = max((Map.get(atk, :toughness) || 0) - Map.get(atk, :damage_marked, 0), 0)

    # First strike combat damage step
    fs_blockers =
      Enum.filter(blockers, fn b ->
        kws = Map.get(b, :keywords, [])
        :first_strike in kws or :double_strike in kws
      end)

    fs_dmg_to_atk = Enum.reduce(fs_blockers, 0, &(&2 + creature_power(&1)))

    fs_dt_to_atk? =
      Enum.any?(
        fs_blockers,
        &(:deathtouch in Map.get(&1, :keywords, []) and creature_power(&1) > 0)
      )

    atk_dies_fs? =
      not a_ind? and (fs_dmg_to_atk >= a_rem_t or fs_dt_to_atk?)

    {surviving_after_fs, dead_fs} =
      if a_fs? do
        assign_attacker_damage_to_blockers(a_pwr, a_dt?, blockers)
      else
        {blockers, 0}
      end

    if atk_dies_fs? do
      {true, dead_fs}
    else
      # Regular combat damage step
      reg_blockers =
        Enum.filter(surviving_after_fs, fn b ->
          kws = Map.get(b, :keywords, [])
          :first_strike not in kws or :double_strike in kws
        end)

      reg_dmg_to_atk = Enum.reduce(reg_blockers, 0, &(&2 + creature_power(&1)))

      reg_dt_to_atk? =
        Enum.any?(
          reg_blockers,
          &(:deathtouch in Map.get(&1, :keywords, []) and creature_power(&1) > 0)
        )

      atk_dies? =
        not a_ind? and
          (fs_dmg_to_atk + reg_dmg_to_atk >= a_rem_t or fs_dt_to_atk? or reg_dt_to_atk?)

      dead_reg =
        if a_reg? do
          {_rem, d} = assign_attacker_damage_to_blockers(a_pwr, a_dt?, surviving_after_fs)
          d
        else
          0
        end

      {atk_dies?, dead_fs + dead_reg}
    end
  end

  defp assign_attacker_damage_to_blockers(dmg, _dt?, blockers) when dmg <= 0, do: {blockers, 0}

  defp assign_attacker_damage_to_blockers(dmg, dt?, blockers) do
    # Order blockers strongest-first (worst-case attacker kill priority)
    ordered = Enum.sort_by(blockers, &(-creature_stat_rank(&1)))

    {survivors_rev, dead, _left} =
      Enum.reduce(ordered, {[], 0, dmg}, fn b, {surv, d, left} ->
        rem_t = max((Map.get(b, :toughness) || 0) - Map.get(b, :damage_marked, 0), 1)
        needed = if dt?, do: 1, else: rem_t
        ind? = :indestructible in Map.get(b, :keywords, [])

        if left >= needed do
          if ind?,
            do: {[b | surv], d, left - needed},
            else: {surv, d + 1, left - needed}
        else
          {[b | surv], d, 0}
        end
      end)

    {Enum.reverse(survivors_rev), dead}
  end

  defp estimate_trample_overflow(nil, _bids, _by_id), do: 0

  defp estimate_trample_overflow(atk, bids, by_id) do
    a_kws = Map.get(atk, :keywords, [])

    if :trample in a_kws do
      atk_pwr = unblocked_combat_damage(atk)
      deathtouch? = :deathtouch in a_kws

      absorbed =
        Enum.reduce(bids, 0, fn bid, sum ->
          b = Map.get(by_id, bid)

          cond do
            is_nil(b) -> sum
            deathtouch? -> sum + 1
            true -> sum + max((Map.get(b, :toughness) || 0) - Map.get(b, :damage_marked, 0), 0)
          end
        end)

      max(atk_pwr - absorbed, 0)
    else
      0
    end
  end

  defp format_block_damage_note(unblk, trample, player_dmg, lifelink_gain, life_ctx) do
    base =
      case {unblk, trample} do
        {0, 0} -> "0 damage taken"
        {u, 0} -> "take #{u} unblocked"
        {0, t} -> "take #{t} trample"
        {u, t} -> "take #{u} unblocked + #{t} trample = #{u + t} total"
      end

    net_dmg = player_dmg - lifelink_gain

    ll_note =
      cond do
        lifelink_gain > 0 and net_dmg < 0 ->
          ", +#{lifelink_gain} lifelink (net +#{abs(net_dmg)} life!)"

        lifelink_gain > 0 ->
          ", +#{lifelink_gain} lifelink"

        true ->
          ""
      end

    " (#{base}#{ll_note}#{format_lethal_suffix(net_dmg, life_ctx)})"
  end

  defp format_lethal_suffix(player_dmg, %{my_life: life, no_block_lethal?: no_blk_lethal?})
       when is_integer(life) and life > 0 do
    cond do
      player_dmg >= life -> " — LETHAL at #{life} life! YOU LOSE"
      no_blk_lethal? -> " — survives at #{life - player_dmg} life"
      true -> ""
    end
  end

  defp format_lethal_suffix(_player_dmg, _life_ctx), do: ""

  @doc """
  Estimates pairwise evasion for attack previews. Only a live engine offer
  can determine which blocks are legal at declaration time.
  """
  @spec legal_block?(map() | nil, map() | nil) :: boolean()
  def legal_block?(nil, _attacker), do: true
  def legal_block?(_blocker, nil), do: true

  def legal_block?(blocker, attacker) do
    keywords = Map.get(attacker, :keywords, [])

    not (:unblockable in keywords or :can_not_be_blocked in keywords) and
      not protected_from_blocker?(blocker, keywords) and
      Preme.Combat.Evasion.check(evasion_chars(attacker), evasion_chars(blocker), %{
        ignore?: false,
        as_shadow?: false
      }) == :ok
  end

  defp evasion_chars(obj) do
    %{
      keywords: MapSet.new(obj[:keywords] || []),
      colors: obj[:colors] || [],
      types: obj[:types] || [],
      power: obj[:power] || 0
    }
  end

  defp protected_from_blocker?(blocker, a_kws) do
    b_colors = Map.get(blocker, :colors, [])
    b_subtypes = Map.get(blocker, :subtypes, [])

    Enum.any?(a_kws, fn
      {:protection, qual} when is_binary(qual) ->
        down = String.downcase(qual)

        case Map.fetch(@color_map, down) do
          {:ok, color_atom} -> color_atom in b_colors
          :error -> Enum.any?(b_subtypes, &subtype_matches_protection?(&1, down))
        end

      {:protection, color_atom} when is_atom(color_atom) ->
        color_atom in b_colors

      _ ->
        false
    end)
  end

  defp subtype_matches_protection?(subtype, down_qual) do
    sub = String.downcase(subtype)
    sub == down_qual or sub <> "s" == down_qual
  end

  # --- Coordinated Scry / Surveil ---

  @doc """
  Plans a coordinated Scry or Surveil decision.

  For 2–3 cards, returns `{:joint, plans}` where each plan is
  `{result_map, api_desc, pretty_desc, card_outcomes}` (deduplicating symmetric
  card names and ordering top cards explicitly).
  """
  @spec plan_scry_or_surveil([map()], map(), {atom(), atom()}, {String.t(), String.t()}) ::
          {:single, map()}
          | {:joint, [{map(), String.t(), String.t(), [map()]}]}
          | {:partition, [map()]}
  def plan_scry_or_surveil([only], _proj, _keys, _labels), do: {:single, only}

  def plan_scry_or_surveil(cards, proj, {top_key, rest_key}, {top_lbl, rest_lbl})
      when length(cards) in 2..3 do
    indexed =
      Enum.map(cards, fn c ->
        oid = card_id(c)
        name = card_name(c, proj)
        desc = card_desc(c, proj)
        {oid, name, desc}
      end)

    raw_plans =
      for top_subset <- subsets(indexed),
          top_ordered <- permutations(top_subset) do
        top_ids = MapSet.new(top_ordered, &elem(&1, 0))
        rest_items = Enum.reject(indexed, &MapSet.member?(top_ids, elem(&1, 0)))
        {top_ordered, rest_items}
      end

    plans =
      raw_plans
      |> dedup_by_signature(fn {top_ord, rest_items} ->
        {Enum.map(top_ord, &elem(&1, 1)), rest_items |> Enum.map(&elem(&1, 1)) |> Enum.sort()}
      end)
      |> Enum.map(fn {top_ord, rest_items} ->
        result_map = %{
          top_key => Enum.map(top_ord, &elem(&1, 0)),
          rest_key => Enum.map(rest_items, &elem(&1, 0))
        }

        {api, pretty} = format_scry_plan(top_ord, rest_items, top_lbl, rest_lbl)
        outcomes = build_scry_outcomes(top_ord, rest_items, top_lbl, rest_lbl)
        {result_map, api, pretty, outcomes}
      end)

    {:joint, plans}
  end

  def plan_scry_or_surveil(cards, _proj, _keys, _labels), do: {:partition, cards}

  defp format_scry_plan([], rest_items, _top_lbl, rest_lbl) do
    names = Enum.map_join(rest_items, ", ", &elem(&1, 1))
    {"Put all on #{String.downcase(rest_lbl)}: #{names}", "#{rest_lbl}: all (#{names})"}
  end

  defp format_scry_plan(top_ord, [], top_lbl, _rest_lbl) do
    top_names = Enum.map_join(top_ord, " → ", &elem(&1, 1))
    top_descs = Enum.map_join(top_ord, ", then ", &elem(&1, 2))

    {"Keep all on #{String.downcase(top_lbl)} (draw order): #{top_descs}",
     "#{top_lbl}: #{top_names}"}
  end

  defp format_scry_plan(top_ord, rest_items, top_lbl, rest_lbl) do
    top_names = Enum.map_join(top_ord, " → ", &elem(&1, 1))
    rest_names = Enum.map_join(rest_items, ", ", &elem(&1, 1))

    api =
      "#{top_lbl} (draw order): #{Enum.map_join(top_ord, ", then ", &elem(&1, 2))} | " <>
        "#{rest_lbl}: #{rest_names}"

    pretty = "#{top_lbl}: #{top_names} · #{rest_lbl}: #{rest_names}"
    {api, pretty}
  end

  defp build_scry_outcomes(top_ord, rest_items, top_lbl, rest_lbl) do
    top_outcomes =
      top_ord
      |> Enum.with_index(1)
      |> Enum.map(fn {{oid, name, _desc}, idx} ->
        %{object_id: oid, name: name, dest: top_lbl, order: idx}
      end)

    rest_outcomes =
      Enum.map(rest_items, fn {oid, name, _desc} ->
        %{object_id: oid, name: name, dest: rest_lbl, order: nil}
      end)

    top_outcomes ++ rest_outcomes
  end

  # --- Coordinated Top-of-Library Ordering ---

  @doc """
  Plans a top-of-library ordering decision (`:order_library_cards` with
  `:top_any_order`). Uses exact permutations in one `choice` call for 2–3 cards.
  """
  @spec plan_top_order([map()], map()) ::
          {:joint, [{[integer()], String.t(), String.t()}]} | :score
  def plan_top_order(cards, proj) when length(cards) in 2..3 do
    indexed = Enum.map(cards, &{card_id(&1), card_name(&1, proj), card_desc(&1, proj)})

    items =
      indexed
      |> permutations()
      |> dedup_by_signature(fn perm -> Enum.map(perm, &elem(&1, 1)) end)
      |> Enum.map(fn perm ->
        ids = Enum.map(perm, &elem(&1, 0))
        pretty = "Top → " <> Enum.map_join(perm, ", then ", &elem(&1, 1))
        api = "Top-to-bottom draw order: " <> Enum.map_join(perm, " -> ", &elem(&1, 2))
        {ids, api, pretty}
      end)

    {:joint, items}
  end

  def plan_top_order(_cards, _proj), do: :score

  # --- Combinatorics & Helpers ---

  defp group_symmetric_ids(ids, by_id, attached) do
    {map, order_rev} =
      Enum.reduce(ids, {%{}, []}, fn id, {acc, order} ->
        key = ActionDedup.object_equivalence_key(Map.get(by_id, id), id, attached)

        if Map.has_key?(acc, key) do
          {Map.update!(acc, key, &(&1 ++ [id])), order}
        else
          {Map.put(acc, key, [id]), [key | order]}
        end
      end)

    order_rev |> Enum.reverse() |> Enum.map(&Map.fetch!(map, &1))
  end

  defp cartesian_counts(groups) do
    Enum.reduce(groups, [[]], fn group, acc ->
      for prefix <- acc, count <- 0..length(group) do
        prefix ++ Enum.take(group, count)
      end
    end)
  end

  defp subsets([]), do: [[]]

  defp subsets([head | tail]) do
    rest = subsets(tail)
    rest ++ Enum.map(rest, &[head | &1])
  end

  defp permutations([]), do: [[]]

  defp permutations(list) do
    for elem <- list, rest <- permutations(List.delete(list, elem)), do: [elem | rest]
  end

  defp dedup_by_signature(list, sig_fun) do
    {kept_rev, _seen} =
      Enum.reduce(list, {[], MapSet.new()}, fn item, {acc, seen} ->
        sig = sig_fun.(item)

        if MapSet.member?(seen, sig) do
          {acc, seen}
        else
          {[item | acc], MapSet.put(seen, sig)}
        end
      end)

    Enum.reverse(kept_rev)
  end

  defp sort_creatures_strongest_first(ids, by_id) do
    Enum.sort_by(ids, fn id -> -creature_stat_rank(Map.get(by_id, id)) end)
  end

  defp creature_power(%{power: p}) when is_integer(p), do: max(p, 0)
  defp creature_power(_), do: 0

  defp creature_stat_rank(%{power: p, toughness: t}) when is_integer(p) and is_integer(t),
    do: p * 10 + t

  defp creature_stat_rank(_), do: 0

  defp ambiguous_stat_names(ids, by_id) do
    ids
    |> Enum.map(&Map.get(by_id, &1))
    |> Enum.filter(&is_map/1)
    |> Enum.group_by(&Map.get(&1, :name), &{Map.get(&1, :power), Map.get(&1, :toughness)})
    |> Enum.filter(fn {name, stats} -> is_binary(name) and length(Enum.uniq(stats)) > 1 end)
    |> MapSet.new(&elem(&1, 0))
  end

  defp format_compact_names(objs, ambig) do
    objs
    |> Enum.map(fn {id, o} ->
      name = short_creature_name(o, id)

      if is_map(o) and MapSet.member?(ambig, Map.get(o, :name)) and
           is_integer(Map.get(o, :power)) and is_integer(Map.get(o, :toughness)) do
        "#{name} (#{o.power}/#{o.toughness})"
      else
        name
      end
    end)
    |> Enum.frequencies()
    |> Enum.sort()
    |> Enum.map_join(", ", fn {name, n} -> if(n > 1, do: "#{n}x #{name}", else: name) end)
  end

  defp short_creature_name(%{face_down?: true}, _id), do: "Face-down 2/2"
  defp short_creature_name(%{name: name}, _id) when is_binary(name) and name != "", do: name
  defp short_creature_name(_, id), do: "##{id}"

  defp build_attack_tactical_ctx(proj, candidates, only_target, by_id, crackback_hint?) do
    me = Map.get(proj, :viewer_id)
    opp_id = Enum.find(Map.get(proj, :turn_order, []), &(&1 != me))
    my_life = get_in(proj, [:players, me, :life])
    opp_life = if opp_id, do: get_in(proj, [:players, opp_id, :life]), else: nil
    bf = Map.get(proj, :battlefield, [])

    opp_creatures =
      Enum.filter(bf, fn o ->
        o.controller_id != me and :creature in Map.get(o, :types, [])
      end)

    opp_untapped_blockers =
      Enum.filter(opp_creatures, &(not Map.get(&1, :tapped?, false)))

    opp_crackback_powers =
      opp_creatures
      |> Enum.reject(&(:defender in Map.get(&1, :keywords, [])))
      |> Enum.map(&unblocked_combat_damage/1)
      |> Enum.filter(&(&1 > 0))
      |> Enum.sort(:desc)

    my_non_cand_blockers =
      bf
      |> Enum.count(fn o ->
        o.controller_id == me and :creature in Map.get(o, :types, []) and
          not Map.get(o, :tapped?, false) and o.object_id not in candidates
      end)

    %{
      my_life: my_life,
      opp_life: opp_life,
      crackback_hint?: crackback_hint?,
      player_target?: is_nil(only_target) or match?({:player, _}, only_target),
      opp_untapped_blockers: opp_untapped_blockers,
      opp_crackback_powers: opp_crackback_powers,
      my_non_cand_blockers: my_non_cand_blockers,
      all_candidates: candidates,
      by_id: by_id
    }
  end

  defp format_attack_tactical_suffix(_chosen_ids, _player_aids, _player_pwr, _by_id, nil), do: ""

  defp format_attack_tactical_suffix(chosen_ids, player_aids, _player_pwr, by_id, ctx) do
    player_atks =
      player_aids
      |> Enum.map(&Map.get(by_id, &1))
      |> Enum.reject(&is_nil/1)

    unblockable_pwr =
      player_atks
      |> Enum.filter(&attacker_unblockable_now?(&1, ctx.opp_untapped_blockers))
      |> Enum.reduce(0, &(&2 + unblocked_combat_damage(&1)))

    guaranteed_player_dmg =
      guaranteed_damage_through_blocks(player_atks, ctx.opp_untapped_blockers)

    cond do
      is_integer(ctx.opp_life) and ctx.opp_life > 0 and guaranteed_player_dmg >= ctx.opp_life ->
        if ctx.opp_untapped_blockers == [],
          do: " — LETHAL at #{ctx.opp_life} life! WINS THE GAME",
          else:
            " — GUARANTEED LETHAL (#{guaranteed_player_dmg}+ dmg even through blocks vs #{ctx.opp_life} life)! WINS THE GAME"

      ctx.crackback_hint? and crackback_lethal_warning?(chosen_ids, by_id, ctx) ->
        " — CAUTION: leaves you open to lethal crackback at #{ctx.my_life} life"

      true ->
        dmg_note =
          cond do
            ctx.opp_untapped_blockers == [] ->
              ""

            guaranteed_player_dmg > unblockable_pwr and guaranteed_player_dmg > 0 ->
              " [at least #{guaranteed_player_dmg} guaranteed dmg through blocks]"

            unblockable_pwr > 0 ->
              " [#{unblockable_pwr} guaranteed evasive dmg]"

            true ->
              ""
          end

        eaten_names =
          chosen_ids
          |> Enum.map(&Map.get(by_id, &1))
          |> Enum.filter(fn atk ->
            atk != nil and not menace?(atk) and
              eaten_free_by_untapped_blocker?(atk, ctx.opp_untapped_blockers)
          end)
          |> Enum.map(&short_creature_name(&1, &1.object_id))
          |> Enum.uniq()

        eaten_note =
          if eaten_names != [],
            do: " [CAUTION: #{Enum.join(eaten_names, ", ")} eaten free by untapped blocker]",
            else: ""

        chosen_objs = chosen_ids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)

        vig_note =
          if eaten_names == [] and chosen_objs != [] and
               Enum.all?(chosen_objs, &(:vigilance in Map.get(&1, :keywords, []))),
             do: " [VIGILANCE — stays untapped to block!]",
             else: ""

        dmg_note <> eaten_note <> vig_note
    end
  end

  defp format_planeswalker_kill_note(_by_tgt, _by_id, nil), do: ""

  defp format_planeswalker_kill_note(by_tgt, by_id, ctx) do
    kills =
      by_tgt
      |> Enum.flat_map(fn
        {{:object, pw_oid}, aids} ->
          case Map.get(by_id, pw_oid) do
            %{types: types} = pw ->
              loyalty = Map.get(pw, :loyalty) || get_in(pw, [:counters, :loyalty])

              if :planeswalker in List.wrap(types) and is_integer(loyalty) and loyalty > 0 do
                atks = aids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)
                gd = guaranteed_damage_through_blocks(atks, ctx.opp_untapped_blockers, false)
                if gd >= loyalty, do: [short_creature_name(pw, pw_oid)], else: []
              else
                []
              end

            _ ->
              []
          end

        _ ->
          []
      end)

    if kills != [], do: " [KILLS #{Enum.join(kills, ", ")}!]", else: ""
  end

  # Sound worst-case lower bound on net damage an attack squad deals to a player
  # (or planeswalker when count_lifelink? == false) even under opponent's best legal blocks.
  defp guaranteed_damage_through_blocks(atks, opp_blockers, count_lifelink? \\ true)
  defp guaranteed_damage_through_blocks([], _opp_blockers, _count_lifelink?), do: 0

  defp guaranteed_damage_through_blocks(atks, [], _count_lifelink?) do
    Enum.reduce(atks, 0, &(&2 + unblocked_combat_damage(&1)))
  end

  defp guaranteed_damage_through_blocks(atks, opp_blockers, count_lifelink?) do
    {unblockables, blockables} =
      Enum.split_with(atks, &attacker_unblockable_now?(&1, opp_blockers))

    unblockable_dmg = Enum.reduce(unblockables, 0, &(&2 + unblocked_combat_damage(&1)))

    # Conservative upper bound on max damage opponent's blockers can prevent:
    # Each blocker stops at most the single biggest legal attacker (or its toughness on trample),
    # plus its own lifelink gain if count_lifelink? is true.
    max_lifelink_gain =
      if count_lifelink? do
        opp_blockers
        |> Enum.filter(fn b ->
          :lifelink in Map.get(b, :keywords, []) and
            Enum.any?(blockables, &legal_block?(b, &1))
        end)
        |> Enum.reduce(0, &(&2 + unblocked_combat_damage(&1)))
      else
        0
      end

    # Track remaining unblocked damage on each blockable attacker; assign each blocker
    # greedily to whichever legal attacker yields the largest damage reduction.
    # For non-trampler: 1 blocker reduces remaining damage to 0; for trampler: reduces by toughness (or 1 if deathtouch).
    init_rem =
      blockables
      |> Enum.with_index()
      |> Map.new(fn {atk, idx} ->
        {idx, {atk, unblocked_combat_damage(atk)}}
      end)

    # Sort blockers: fewest legal targets first (so constrained blockers match first), then largest toughness
    ordered_blockers =
      Enum.sort_by(opp_blockers, fn b ->
        legal_cnt = Enum.count(blockables, &legal_block?(b, &1))
        t = max((Map.get(b, :toughness) || 0) - Map.get(b, :damage_marked, 0), 0)
        {legal_cnt, -t}
      end)

    rem_after_blocks =
      Enum.reduce(ordered_blockers, init_rem, fn blk, rem_map ->
        b_t = max((Map.get(blk, :toughness) || 0) - Map.get(blk, :damage_marked, 0), 0)

        best =
          rem_map
          |> Enum.filter(fn {_idx, {atk, rem_d}} -> rem_d > 0 and legal_block?(blk, atk) end)
          |> Enum.map(fn {idx, {atk, rem_d}} ->
            kws = Map.get(atk, :keywords, [])

            prevented =
              if :trample in kws do
                if :deathtouch in kws, do: min(rem_d, 1), else: min(rem_d, b_t)
              else
                rem_d
              end

            {idx, atk, rem_d, prevented}
          end)
          |> Enum.max_by(&elem(&1, 3), fn -> nil end)

        case best do
          {idx, atk, rem_d, prevented} ->
            Map.put(rem_map, idx, {atk, max(rem_d - prevented, 0)})

          nil ->
            rem_map
        end
      end)

    blockable_rem =
      Enum.reduce(rem_after_blocks, 0, fn {_idx, {_atk, rem_d}}, acc -> acc + rem_d end)

    max(unblockable_dmg + blockable_rem - max_lifelink_gain, 0)
  end

  defp attacker_unblockable_now?(atk, opp_blockers) do
    legal_cnt = Enum.count(opp_blockers, &legal_block?(&1, atk))
    if menace?(atk), do: legal_cnt < 2, else: legal_cnt == 0
  end

  defp eaten_free_by_untapped_blocker?(atk, opp_blockers) do
    Enum.any?(opp_blockers, fn blk ->
      legal_block?(blk, atk) and simulate_combat_outcome(atk, [blk]) == {true, 0}
    end)
  end

  defp crackback_lethal_warning?(chosen_ids, by_id, ctx) do
    if is_integer(ctx.my_life) and ctx.my_life > 0 and ctx.opp_crackback_powers != [] do
      tapped_attackers =
        Enum.count(chosen_ids, fn id ->
          o = Map.get(by_id, id)
          :vigilance not in Map.get(o || %{}, :keywords, [])
        end)

      if tapped_attackers == 0 do
        false
      else
        rem_blockers = ctx.my_non_cand_blockers + length(ctx.all_candidates) - tapped_attackers
        # Conservative estimate: each remaining blocker stops one largest opposing attacker
        unblocked_crackback =
          ctx.opp_crackback_powers |> Enum.drop(rem_blockers) |> Enum.sum()

        hold_all_crackback =
          ctx.opp_crackback_powers
          |> Enum.drop(ctx.my_non_cand_blockers + length(ctx.all_candidates))
          |> Enum.sum()

        unblocked_crackback >= ctx.my_life and hold_all_crackback < ctx.my_life
      end
    else
      false
    end
  end

  defp card_id(%{object_id: oid}), do: oid
  defp card_id(oid) when is_integer(oid), do: oid

  defp card_name(%{name: name}, _proj) when is_binary(name) and name != "", do: name

  defp card_name(oid, proj) when is_integer(oid) do
    case StateFormatter.find_object(proj, oid) do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> "Card ##{oid}"
    end
  end

  defp card_name(other, _proj), do: inspect(other)

  defp card_desc(%{object_id: _} = c, _proj), do: ModelContext.format_object(c, false)

  defp card_desc(oid, proj) when is_integer(oid) do
    case StateFormatter.find_object(proj, oid) do
      nil -> "Card ##{oid}"
      obj -> ModelContext.format_object(obj, false)
    end
  end

  defp card_desc(other, _proj), do: inspect(other)
end
