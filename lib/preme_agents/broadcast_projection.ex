defmodule PremeAgents.BroadcastProjection do
  @moduledoc """
  Builds an open-hands broadcast projection and dual-seat merged event stream
  from `Preme.Projection` without touching `%Preme.GameState{}` internals.

  Both seats' hands are projected face-up (like Magic tournament coverage) while
  keeping the exact projected object shape expected by board components, the
  game log, and the motion cue engine.
  """

  alias Preme.Characteristics
  alias Preme.GameState
  alias Preme.Projection

  @type seat_id :: String.t()

  @doc """
  Projects `state` for an open-hands broadcast with `bottom_pid` at the bottom
  and `top_pid` at the top. Both players' hands are lists of full face-up
  projected card objects.
  """
  @spec for_broadcast(GameState.t(), seat_id(), seat_id()) :: map()
  def for_broadcast(%GameState{} = state, bottom_pid, top_pid)
      when is_binary(bottom_pid) and is_binary(top_pid) do
    snapshot = Characteristics.snapshot(state)
    bottom_proj = Projection.for_player_with_snapshot(state, snapshot, bottom_pid)
    top_proj = Projection.for_player_with_snapshot(state, snapshot, top_pid)

    merged_players = merge_players(bottom_proj.players, top_proj.players, top_pid)
    merged_battlefield = merge_zone_objects(bottom_proj.battlefield, top_proj.battlefield)
    merged_exile = merge_zone_objects(bottom_proj.exile, top_proj.exile)

    broadcast_prompt =
      extract_broadcast_prompt(bottom_proj.pending_prompt, top_proj.pending_prompt)

    bottom_proj
    |> Map.put(:broadcast?, true)
    |> Map.put(:bottom_player_id, bottom_pid)
    |> Map.put(:top_player_id, top_pid)
    |> Map.put(:players, merged_players)
    |> Map.put(:battlefield, merged_battlefield)
    |> Map.put(:exile, merged_exile)
    |> Map.put(:pending_prompt, broadcast_prompt)
  end

  @doc """
  Filters raw engine events from `before_state -> after_state` for both seats
  and merges them so cards drawn, discarded, scried, or mulliganed by either
  player retain their face-up card identity and object IDs for the broadcast
  game log and motion cues.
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
    bottom_events = Projection.filter_events(raw_events, before_state, after_state, bottom_pid)
    top_events = Projection.filter_events(raw_events, before_state, after_state, top_pid)
    merge_filtered_events(bottom_events, top_events)
  end

  @doc """
  Merges two per-seat filtered event lists into a single open-hands broadcast
  event list.
  """
  @spec merge_filtered_events([map()], [map()]) :: [map()]
  def merge_filtered_events(bottom_events, top_events)
      when is_list(bottom_events) and is_list(top_events) do
    if length(bottom_events) == length(top_events) and
         Enum.zip_with(bottom_events, top_events, &(Map.get(&1, :type) == Map.get(&2, :type)))
         |> Enum.all?() do
      Enum.zip_with(bottom_events, top_events, &merge_event/2)
    else
      align_and_merge_events(bottom_events, top_events, [])
    end
  end

  defp merge_players(bottom_players, top_players, top_pid) do
    case {Map.get(bottom_players, top_pid), Map.get(top_players, top_pid)} do
      {%{} = bp, %{} = tp} ->
        merged_lib =
          if is_nil(get_in(bp, [:library, :top])) and not is_nil(get_in(tp, [:library, :top])) do
            tp.library
          else
            bp.library
          end

        merged_top =
          bp
          |> Map.put(:hand, tp.hand)
          |> Map.put(:library, merged_lib)

        Map.put(bottom_players, top_pid, merged_top)

      _ ->
        bottom_players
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
      %{face_down?: true, object_id: oid} = b_obj when is_integer(oid) ->
        case Map.get(top_by_id, oid) do
          %{name: name} = t_obj when is_binary(name) and name != "" ->
            Map.put(t_obj, :revealed_to_broadcast?, true)

          _ ->
            b_obj
        end

      b_obj ->
        b_obj
    end)
  end

  defp merge_zone_objects(bottom_objs, _top_objs), do: bottom_objs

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

  defp align_and_merge_events([], [], acc), do: Enum.reverse(acc)
  defp align_and_merge_events([b | bt], [], acc), do: align_and_merge_events(bt, [], [b | acc])
  defp align_and_merge_events([], [t | tt], acc), do: align_and_merge_events([], tt, [t | acc])

  defp align_and_merge_events([b | bt], [t | tt], acc) do
    if Map.get(b, :type) == Map.get(t, :type) do
      align_and_merge_events(bt, tt, [merge_event(b, t) | acc])
    else
      cond do
        Enum.any?(tt, &(Map.get(&1, :type) == Map.get(b, :type))) ->
          align_and_merge_events([b | bt], tt, [t | acc])

        Enum.any?(bt, &(Map.get(&1, :type) == Map.get(t, :type))) ->
          align_and_merge_events(bt, [t | tt], [b | acc])

        true ->
          align_and_merge_events(bt, tt, [t, b | acc])
      end
    end
  end

  defp merge_event(ev1, ev2) when is_map(ev1) and is_map(ev2) do
    Map.merge(ev1, ev2, fn _key, v1, v2 -> prefer_richer_value(v1, v2) end)
  end

  defp prefer_richer_value(nil, v2), do: v2
  defp prefer_richer_value(v1, nil), do: v1
  defp prefer_richer_value(%{hidden?: true}, %{hidden?: false} = v2), do: v2
  defp prefer_richer_value(%{hidden?: false} = v1, %{hidden?: true}), do: v1

  defp prefer_richer_value(%{name: nil} = m1, %{name: name} = m2) when is_binary(name) do
    Map.merge(m1, m2, fn _k, a, b -> prefer_richer_value(a, b) end)
  end

  defp prefer_richer_value(%{object_id: nil} = m1, %{object_id: oid} = m2) when is_integer(oid) do
    Map.merge(m1, m2, fn _k, a, b -> prefer_richer_value(a, b) end)
  end

  defp prefer_richer_value(v1, v2) when is_list(v1) and is_list(v2) do
    cond do
      v1 == [] and v2 != [] -> v2
      v2 == [] and v1 != [] -> v1
      length(v1) == length(v2) -> Enum.zip_with(v1, v2, &prefer_richer_value/2)
      true -> v1
    end
  end

  defp prefer_richer_value(v1, _v2), do: v1
end
