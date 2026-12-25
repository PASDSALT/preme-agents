defmodule PremeAgents.BroadcastProjection do
  @moduledoc """
  Builds an open-hands broadcast projection and dual-seat merged event stream
  from `Preme.Projection` without touching `%Preme.GameState{}` internals.

  Both seats' hands are projected face-up (like Magic tournament coverage) and
  both seats' permitted face-down identities (controlled Morph/Disguise
  permanents and spells on the stack, owned Foretold cards in exile) are
  preserved symmetrically across seats, while cards hidden from both seats
  (such as unrevealed face-down exiled cards) remain redacted.

  Broadcast projections carry `broadcast?: true` and must never be fed into
  decision-making (`DecisionClient`, `SmartPass`, or model prompts).
  """

  alias Preme.GameState
  alias Preme.Projection

  @type seat_id :: String.t()

  @scalar_identity_keys [
    :type,
    :actor_player_id,
    :player_id,
    :controller_id,
    :owner_id,
    :from,
    :to,
    :zone,
    :from_zone,
    :to_zone,
    :phase,
    :step,
    :turn_number,
    :amount,
    :delta,
    :new_life,
    :reason,
    :kind,
    :mana_ability?,
    :stack_object_id,
    :counter_type,
    :ability_id,
    :cast_seq
  ]

  @doc """
  Projects `state` for an open-hands broadcast with `bottom_pid` at the bottom
  and `top_pid` at the top. Both players' hands are lists of full face-up
  projected card objects, and permitted face-down identities on `:battlefield`,
  `:stack`, and `:exile` are merged symmetrically across seats.
  """
  @spec for_broadcast(GameState.t(), seat_id(), seat_id()) :: map()
  def for_broadcast(%GameState{} = state, bottom_pid, top_pid)
      when is_binary(bottom_pid) and is_binary(top_pid) do
    %{^bottom_pid => bottom_proj, ^top_pid => top_proj} =
      Projection.for_players(state, [bottom_pid, top_pid])

    merged_players = merge_players(bottom_proj.players, top_proj.players, bottom_pid, top_pid)
    merged_battlefield = merge_zone_objects(bottom_proj.battlefield, top_proj.battlefield)
    merged_stack = merge_zone_objects(bottom_proj.stack, top_proj.stack)
    merged_exile = merge_zone_objects(bottom_proj.exile, top_proj.exile)

    broadcast_prompt =
      extract_broadcast_prompt(bottom_proj.pending_prompt, top_proj.pending_prompt)

    bottom_proj
    |> Map.put(:broadcast?, true)
    |> Map.put(:bottom_player_id, bottom_pid)
    |> Map.put(:top_player_id, top_pid)
    |> Map.put(:players, merged_players)
    |> Map.put(:battlefield, merged_battlefield)
    |> Map.put(:stack, merged_stack)
    |> Map.put(:exile, merged_exile)
    |> Map.put(:pending_prompt, broadcast_prompt)
  end

  @doc """
  Filters raw engine events from `before_state -> after_state` for both seats
  using a single shared `Preme.Projection.event_filter/3` pass and merges them
  structurally without misaligning repeated event types.
  """
  @spec filter_events([term()], GameState.t(), GameState.t(), seat_id(), seat_id()) :: [map()]
  def filter_events([], _before_state, _after_state, _bottom_pid, _top_pid), do: []

  def filter_events(
        raw_events,
        %GameState{} = before_state,
        %GameState{} = after_state,
        bottom_pid,
        top_pid
      )
      when is_list(raw_events) and is_binary(bottom_pid) and is_binary(top_pid) do
    filter_fn = Projection.event_filter(raw_events, before_state, after_state)
    bottom_events = filter_fn.(bottom_pid)
    top_events = filter_fn.(top_pid)
    merge_filtered_events(bottom_events, top_events)
  end

  @doc """
  Merges two per-seat filtered event lists into a single open-hands broadcast
  event list using structural compatibility checks and order-preserving
  alignment so repeated event types where one viewer sees fewer events never
  merge unrelated events.
  """
  @spec merge_filtered_events([map()], [map()]) :: [map()]
  def merge_filtered_events(bottom_events, top_events)
      when is_list(bottom_events) and is_list(top_events) do
    if length(bottom_events) == length(top_events) and
         Enum.zip_with(bottom_events, top_events, &events_compatible?/2)
         |> Enum.all?() do
      Enum.zip_with(bottom_events, top_events, &merge_event/2)
    else
      dp_align_and_merge(bottom_events, top_events)
    end
  end

  defp merge_players(bottom_players, top_players, bottom_pid, top_pid) do
    bottom_players
    |> merge_one_player(top_players, top_pid)
    |> merge_one_player(top_players, bottom_pid)
  end

  defp merge_one_player(players_acc, top_players, pid) do
    case {Map.get(players_acc, pid), Map.get(top_players, pid)} do
      {%{} = bp, %{} = tp} ->
        merged_hand =
          cond do
            is_list(bp[:hand]) -> bp.hand
            is_list(tp[:hand]) -> tp.hand
            true -> bp[:hand]
          end

        merged_lib =
          case {get_in(bp, [:library, :top]), get_in(tp, [:library, :top])} do
            {nil, top_card} when not is_nil(top_card) -> tp.library
            _ -> bp.library
          end

        merged =
          bp
          |> Map.put(:hand, merged_hand)
          |> Map.put(:library, merged_lib)

        Map.put(players_acc, pid, merged)

      _ ->
        players_acc
    end
  end

  defp merge_zone_objects(bottom_objs, top_objs)
       when is_list(bottom_objs) and is_list(top_objs) do
    top_by_id =
      Enum.reduce(top_objs, %{}, fn
        %{object_id: oid} = obj, acc when is_integer(oid) -> Map.put(acc, oid, obj)
        _, acc -> acc
      end)

    Enum.map(bottom_objs, fn
      %{object_id: oid} = b_obj when is_integer(oid) ->
        case Map.get(top_by_id, oid) do
          %{} = t_obj -> merge_zone_object(b_obj, t_obj)
          nil -> b_obj
        end

      b_obj ->
        b_obj
    end)
  end

  defp merge_zone_objects(bottom_objs, _top_objs), do: bottom_objs

  defp merge_zone_object(b_obj, t_obj) do
    face_down? = Map.get(b_obj, :face_down?, false) or Map.get(t_obj, :face_down?, false)

    if face_down? do
      merge_face_down_object(b_obj, t_obj)
    else
      merge_public_object(b_obj, t_obj)
    end
  end

  defp merge_face_down_object(b_obj, t_obj) do
    b_named? = is_binary(b_obj[:name]) and b_obj[:name] != ""
    t_named? = is_binary(t_obj[:name]) and t_obj[:name] != ""
    b_fu = Map.get(b_obj, :face_up)
    t_fu = Map.get(t_obj, :face_up)

    merged_base =
      cond do
        not b_named? and t_named? ->
          t_obj |> merge_stack_info(b_obj) |> Map.put(:revealed_to_broadcast?, true)

        b_named? and not t_named? ->
          b_obj |> merge_stack_info(t_obj) |> Map.put(:revealed_to_broadcast?, true)

        is_nil(b_fu) and is_map(t_fu) ->
          b_obj
          |> Map.put(:face_up, t_fu)
          |> merge_stack_info(t_obj)
          |> Map.put(:revealed_to_broadcast?, true)

        is_map(b_fu) and is_nil(t_fu) ->
          b_obj
          |> merge_stack_info(t_obj)
          |> Map.put(:revealed_to_broadcast?, true)

        is_map(b_fu) and is_map(t_fu) ->
          b_obj
          |> Map.put(:face_up, prefer_richer_value(b_fu, t_fu))
          |> merge_stack_info(t_obj)

        true ->
          merge_stack_info(b_obj, t_obj)
      end

    merged_base
  end

  defp merge_public_object(b_obj, t_obj) do
    merge_stack_info(b_obj, t_obj)
  end

  defp merge_stack_info(%{stack_info: b_info} = b_obj, %{stack_info: t_info})
       when is_map(b_info) and is_map(t_info) do
    Map.put(b_obj, :stack_info, prefer_richer_value(b_info, t_info))
  end

  defp merge_stack_info(b_obj, _t_obj), do: b_obj

  defp extract_broadcast_prompt(%{kind: kind, player_id: pid} = p, _top_prompt) do
    %{
      kind: kind,
      player_id: pid,
      waiting_for: pid,
      message: Map.get(p, :message)
    }
  end

  defp extract_broadcast_prompt(_bottom_prompt, %{kind: kind, player_id: pid} = p) do
    %{
      kind: kind,
      player_id: pid,
      waiting_for: pid,
      message: Map.get(p, :message)
    }
  end

  defp extract_broadcast_prompt(%{waiting_for: pid}, _top_prompt) do
    %{kind: :waiting, player_id: pid, waiting_for: pid, message: nil}
  end

  defp extract_broadcast_prompt(_bottom, %{waiting_for: pid}) do
    %{kind: :waiting, player_id: pid, waiting_for: pid, message: nil}
  end

  defp extract_broadcast_prompt(_, _), do: nil

  # --- Structural Event Compatibility & Order-Preserving Alignment ---

  defp events_compatible?(e1, e2) when is_map(e1) and is_map(e2) do
    Map.get(e1, :type) == Map.get(e2, :type) and
      scalar_keys_compatible?(e1, e2) and
      viewers_compatible?(Map.get(e1, :viewers), Map.get(e2, :viewers)) and
      shared_structured_fields_compatible?(e1, e2)
  end

  defp events_compatible?(_, _), do: false

  defp scalar_keys_compatible?(e1, e2) do
    Enum.all?(@scalar_identity_keys, fn k ->
      case {Map.get(e1, k), Map.get(e2, k)} do
        {nil, _} -> true
        {_, nil} -> true
        {v1, v2} -> v1 == v2
      end
    end)
  end

  defp viewers_compatible?(nil, _), do: true
  defp viewers_compatible?(_, nil), do: true
  defp viewers_compatible?(v1, v2), do: v1 == v2

  defp shared_structured_fields_compatible?(e1, e2) do
    shared_keys =
      e1
      |> Map.keys()
      |> Enum.filter(&Map.has_key?(e2, &1))
      |> Enum.reject(&(&1 in @scalar_identity_keys or &1 == :viewers))

    Enum.all?(shared_keys, fn k ->
      values_compatible?(Map.get(e1, k), Map.get(e2, k))
    end)
  end

  defp values_compatible?(nil, _), do: true
  defp values_compatible?(_, nil), do: true
  defp values_compatible?(v, v), do: true
  defp values_compatible?(%{hidden?: true}, %{}), do: true
  defp values_compatible?(%{}, %{hidden?: true}), do: true

  defp values_compatible?(m1, m2) when is_map(m1) and is_map(m2) do
    Enum.all?(Map.keys(m1), fn k ->
      if Map.has_key?(m2, k) do
        values_compatible?(Map.get(m1, k), Map.get(m2, k))
      else
        true
      end
    end)
  end

  defp values_compatible?(l1, l2) when is_list(l1) and is_list(l2) do
    cond do
      l1 == [] or l2 == [] ->
        true

      length(l1) != length(l2) ->
        false

      true ->
        Enum.zip_with(l1, l2, &values_compatible?/2) |> Enum.all?()
    end
  end

  defp values_compatible?(_v1, _v2), do: false

  defp match_specificity(e1, e2) do
    base = 100

    exact_matches =
      Enum.reduce(Map.keys(e1), 0, fn k, acc ->
        case {Map.get(e1, k), Map.get(e2, k)} do
          {v, v} when not is_nil(v) -> acc + 1
          _ -> acc
        end
      end)

    base + exact_matches
  end

  defp dp_align_and_merge([], top), do: top
  defp dp_align_and_merge(bottom, []), do: bottom

  defp dp_align_and_merge(bottom, top) do
    b_arr = :array.from_list(bottom)
    t_arr = :array.from_list(top)
    m = length(bottom)
    n = length(top)

    dp =
      Enum.reduce((m - 1)..0//-1, %{}, fn i, acc_i ->
        bi = :array.get(i, b_arr)

        Enum.reduce((n - 1)..0//-1, acc_i, fn j, acc ->
          tj = :array.get(j, t_arr)

          skip_b = Map.get(acc, {i + 1, j}, {0, :done})
          skip_t = Map.get(acc, {i, j + 1}, {0, :done})

          best_skip =
            if elem(skip_b, 0) >= elem(skip_t, 0),
              do: {elem(skip_b, 0), :skip_b},
              else: {elem(skip_t, 0), :skip_t}

          best =
            if events_compatible?(bi, tj) do
              {sub_score, _} = Map.get(acc, {i + 1, j + 1}, {0, :done})
              match_score = sub_score + match_specificity(bi, tj)

              if match_score >= elem(best_skip, 0),
                do: {match_score, :match},
                else: best_skip
            else
              best_skip
            end

          Map.put(acc, {i, j}, best)
        end)
      end)

    reconstruct_alignment(dp, b_arr, t_arr, 0, 0, m, n, [])
  end

  defp reconstruct_alignment(_dp, _b_arr, _t_arr, i, j, m, n, acc) when i >= m and j >= n,
    do: Enum.reverse(acc)

  defp reconstruct_alignment(dp, b_arr, t_arr, i, j, m, n, acc) when i >= m do
    reconstruct_alignment(dp, b_arr, t_arr, i, j + 1, m, n, [:array.get(j, t_arr) | acc])
  end

  defp reconstruct_alignment(dp, b_arr, t_arr, i, j, m, n, acc) when j >= n do
    reconstruct_alignment(dp, b_arr, t_arr, i + 1, j, m, n, [:array.get(i, b_arr) | acc])
  end

  defp reconstruct_alignment(dp, b_arr, t_arr, i, j, m, n, acc) do
    case Map.get(dp, {i, j}) do
      {_, :match} ->
        merged = merge_event(:array.get(i, b_arr), :array.get(j, t_arr))
        reconstruct_alignment(dp, b_arr, t_arr, i + 1, j + 1, m, n, [merged | acc])

      {_, :skip_b} ->
        reconstruct_alignment(dp, b_arr, t_arr, i + 1, j, m, n, [:array.get(i, b_arr) | acc])

      {_, :skip_t} ->
        reconstruct_alignment(dp, b_arr, t_arr, i, j + 1, m, n, [:array.get(j, t_arr) | acc])
    end
  end

  defp merge_event(ev1, ev2) when is_map(ev1) and is_map(ev2) do
    Map.merge(ev1, ev2, fn _key, v1, v2 -> prefer_richer_value(v1, v2) end)
  end

  defp prefer_richer_value(v, v), do: v
  defp prefer_richer_value(nil, v2), do: v2
  defp prefer_richer_value(v1, nil), do: v1
  defp prefer_richer_value(%{hidden?: true}, %{hidden?: false} = v2), do: v2
  defp prefer_richer_value(%{hidden?: false} = v1, %{hidden?: true}), do: v1

  defp prefer_richer_value(m1, m2) when is_map(m1) and is_map(m2) do
    Map.merge(m1, m2, fn _k, a, b -> prefer_richer_value(a, b) end)
  end

  defp prefer_richer_value(v1, v2) when is_list(v1) and is_list(v2) do
    cond do
      v1 == [] and v2 != [] -> v2
      v2 == [] and v1 != [] -> v1
      length(v1) == length(v2) -> Enum.zip_with(v1, v2, &prefer_richer_value/2)
      length(v2) > length(v1) -> v2
      true -> v1
    end
  end

  defp prefer_richer_value(v1, _v2), do: v1
end
