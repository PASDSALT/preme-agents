defmodule PremeAgents.ModelContext do
  @moduledoc """
  Builds the enriched, rules-legal plain-text observation sent to decision
  models (`jev-latest`, `gemini-decision-2`) on every decision:

    * **Open Top 8 Decklists** — your deck's archetype plan and remaining
      library counts (legally computed from cards you've seen), plus the
      opponent's open decklist and unseen card counts (hand + library).
    * **Untapped Mana Breakdown** — exact colors producible by your untapped
      lands/mana sources and floating mana pool.
    * **Full Public Zones** — Players, Stack, Combat, Battlefield, Your Hand,
      Graveyards, and **Exile** (face-up cards + face-down count).
    * **Legal Notepad** — cards legally observed entering the opponent's hand
      (e.g., via bounce or hand reveal) until played or discarded.
    * **Recent Plays** — compact turn-grouped history of the last ~14
      meaningful plays rather than 4 raw engine events.
  """

  alias Preme.ManaCost
  alias Preme.Playtest.StateFormatter

  @max_recent_plays 14
  @max_retained_recent_events 80
  @max_graveyard_names 10
  @max_exile_cards 10
  @max_ability_text_len 520

  @deck_plans %{
    "1998-draw-go" =>
      "Mono-U control: hold counters (Counterspell/Force Spike/Power Sink/Dismiss/Forbid), Disk reset, Capsize/Whispers buyback, Rainbow Efreet.",
    "1998-white-weenie" =>
      "White aggro: unblockable Soltari shadow creatures, Tithe, Crusade/Empyrial Armor, Disenchant, Armageddon/Cataclysm lock.",
    "2004-affinity" =>
      "Ravager Affinity: artifact lands, Ornithopter/Frogmite/Myr Enforcer, Cranial Plating, Arcbound Ravager + Disciple of the Vault, Shrapnel Blast.",
    "2004-uw-control" =>
      "UW control: Annul/Disenchant/Mana Leak, Wrath/Vengeance sweepers, Renewed Faith/Exalted Angel life, Eternal Dragon & Decree of Justice.",
    "2006-zoo" =>
      "Naya aggro-burn: Kird Ape, Isamaru, Watchwolf, Burning-Tree Shaman, Giant Solifuge, Jitte; finish with Shock, Lightning Helix, Char.",
    "2006-orzhov" =>
      "Orzhov midrange: Dark Confidant, Castigate/Mortify/Last Gasp/Wrath, Umezawa's Jitte, Paladin en-Vec, Hand of Cruelty, Ghost Council.",
    "2009-jund" =>
      "Jund midrange: Putrid Leech, Sprouting Thrinax, uncounterable Great Sable Stag, Blightning, Bolt/Terminate/Pulse, Bloodbraid/Bituminous cascade, Garruk, Broodmate Dragon.",
    "2009-uw-control" =>
      "UW control: Preordain, Wall of Omens, Oblivion Ring, Mana Leak/Negate/Cancel, Day of Judgment, Jace TMS, Jace's Ingenuity, Baneslayer, Sun Titan, Colonnade.",
    "2015-jeskai-tempo" =>
      "Jeskai tempo-burn: Swiftspear, Seeker, Mantis Rider, Mentor; Magma Jet/Lightning Strike/Jeskai Charm/Stoke, Valorous Stance/Disdainful Stroke, Dig Through Time.",
    "2015-abzan-midrange" =>
      "Abzan midrange: Thoughtseize, Sylvan Caryatid, Bile Blight/Downfall/Abzan Charm/Utter End/Languish, Siege Rhino, Wingmate Roc, Elspeth.",
    "pauper-mono-u-terror" =>
      "Mono-U tempo: fill GY with Thought Scour/Mental Note/Consider/Preordain/Brainstorm; 1-2 mana Tolarian Terror/Cryptic Serpent; Counterspell/Spell Pierce/Vapor Snag/Boomerang.",
    "pauper-fireblast-burn" =>
      "Mono-R burn: Swiftspear, Flamebreather, Thermo-Alchemist; Bolt, Lava Spike, Rift Bolt, Flame Rift, Burst Lightning, Magma Jet; zero-mana Fireblast finish.",
    "classic-goblins" =>
      "Goblins aggro: Skirk Prospector, Warchief, Chieftain, Krenko, Siege-Gang, Ringleader refill, Mogg Fanatic/Sharpshooter/Bolt, kicked Bushwhacker.",
    "classic-elves" =>
      "Elves ramp: Llanowar/Mystic/Fyndhorn dorks, Heritage Druid/Nettle Sentinel/Quirion Ranger/Archdruid mana explosion, Visionary/Whisperer draw, Ezuri Overrun."
  }

  @meaningful_events MapSet.new([
                       :play_land,
                       :cast_spell,
                       :activate_ability,
                       :counter_stack_object,
                       :declare_attackers,
                       :declare_blockers,
                       :deal_damage,
                       :move_zone,
                       :card_cycled,
                       :life_change
                     ])

  @doc false
  def recent_event_types, do: @meaningful_events

  @doc false
  def summarize_recent_event(%{type: type} = ev) do
    if MapSet.member?(@meaningful_events, type), do: summarize_play(ev), else: nil
  end

  def summarize_recent_event(_), do: nil

  @doc """
  Counts player-filtered events that produce a `RECENT PLAYS:` summary entry.
  """
  @spec count_recent_plays([map()]) :: non_neg_integer()
  def count_recent_plays(events) when is_list(events) do
    Enum.count(events, &(not is_nil(summarize_recent_event(&1))))
  end

  @doc """
  Filters `new_events` down to turn markers and summarizable plays before
  appending to `existing` and trimming to `limit` entries, preserving the most
  recent preceding `:turn_started` marker when older events are dropped.
  """
  @spec append_recent_events([map()], [map()], pos_integer()) :: [map()]
  def append_recent_events(existing, new_events, limit \\ @max_retained_recent_events)
      when is_list(existing) and is_list(new_events) and is_integer(limit) and limit > 0 do
    kept_new = Enum.filter(new_events, &retain_recent_event?/1)

    if kept_new == [] do
      existing
    else
      trim_recent_events(existing ++ kept_new, limit)
    end
  end

  defp retain_recent_event?(%{type: :turn_started}), do: true
  defp retain_recent_event?(ev), do: not is_nil(summarize_recent_event(ev))

  defp trim_recent_events(events, limit) do
    compacted = collapse_turn_markers(events)
    excess = length(compacted) - limit

    if excess <= 0 do
      compacted
    else
      {dropped, kept} = Enum.split(compacted, excess)

      case kept do
        [%{type: :turn_started} | _] ->
          kept

        _ ->
          case dropped |> Enum.reverse() |> Enum.find(&match?(%{type: :turn_started}, &1)) do
            nil -> kept
            turn_ev -> [turn_ev | kept]
          end
      end
    end
  end

  defp collapse_turn_markers(events) do
    events
    |> Enum.reduce([], fn
      %{type: :turn_started} = ev, [%{type: :turn_started} | rest] -> [ev | rest]
      ev, acc -> [ev | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  Annotates projected `:declare_blockers` events with public battlefield
  blocker object IDs and exact distinct blocker counts from the corresponding
  raw `%Preme.Events.DeclareBlockers{}` engine events.

  Face-down creatures on the battlefield have public object IDs in
  `proj.battlefield`, but `Preme.Projection.filter_events/4` omits their
  `blocker` ref because face-down permanents have no name. Restoring the
  public `object_id` (keeping `name: nil`) lets play history distinguish one
  face-down creature blocking two attackers (`blocked (1)`) from two face-down
  creatures each blocking one attacker (`blocked (2)`).
  """
  @spec annotate_declare_blockers([map()], [term()]) :: [map()]
  def annotate_declare_blockers(filtered_events, raw_events)
      when is_list(filtered_events) and is_list(raw_events) do
    raw_blockers =
      Enum.filter(raw_events, &match?(%Preme.Events.DeclareBlockers{}, &1))

    if raw_blockers == [] do
      filtered_events
    else
      {annotated_rev, _remaining} =
        Enum.reduce(filtered_events, {[], raw_blockers}, fn
          %{type: :declare_blockers, player_id: pid, blockers: blks} = ev,
          {acc, [%Preme.Events.DeclareBlockers{player_id: pid, blockers: raw_map} | rest]}
          when is_list(blks) and is_map(raw_map) ->
            annotated = apply_raw_blockers(ev, blks, raw_map)
            {[annotated | acc], rest}

          ev, {acc, rem_raw} ->
            {[ev | acc], rem_raw}
        end)

      Enum.reverse(annotated_rev)
    end
  end

  defp apply_raw_blockers(ev, blks, raw_map) do
    raw_bids =
      for {bid, aids} <- Enum.sort_by(raw_map, &elem(&1, 0)),
          _aid <- aids,
          do: bid

    updated_blks =
      if length(raw_bids) == length(blks) do
        Enum.zip_with(blks, raw_bids, fn entry, bid ->
          case Map.get(entry, :blocker) do
            nil -> Map.put(entry, :blocker, %{object_id: bid, name: nil})
            %{object_id: nil} = b -> Map.put(entry, :blocker, %{b | object_id: bid})
            _ -> entry
          end
        end)
      else
        blks
      end

    ev
    |> Map.put(:blockers, updated_blks)
    |> Map.put(:distinct_blockers, map_size(raw_map))
  end

  @doc """
  Resolves anonymous `:declare_blockers` entries in the current combat using
  `combat.attackers[*].blocked_by` when `raw_events` were not available (for
  example when called through `PremeAgents.Policy` or direct `format_view/3`).
  """
  @spec annotate_declare_blockers_from_combat([map()], map() | nil, integer() | nil) :: [map()]
  def annotate_declare_blockers_from_combat(events, combat, current_turn \\ nil)

  def annotate_declare_blockers_from_combat(events, %{attackers: attackers}, current_turn)
      when is_list(events) and is_list(attackers) do
    combat_pairs =
      for atk <- attackers,
          aid = Map.get(atk, :attacker_id),
          is_integer(aid),
          bid <- Map.get(atk, :blocked_by, []),
          is_integer(bid),
          do: {bid, aid}

    if combat_pairs == [] do
      events
    else
      last_idx =
        events
        |> Enum.with_index()
        |> Enum.reduce(nil, fn
          {%{type: :declare_blockers}, idx}, _ -> idx
          _, acc -> acc
        end)

      if is_nil(last_idx) do
        events
      else
        resolve_last_declare_blockers(events, last_idx, combat_pairs, current_turn)
      end
    end
  end

  def annotate_declare_blockers_from_combat(events, _combat, _current_turn), do: events

  defp resolve_last_declare_blockers(events, last_idx, combat_pairs, current_turn) do
    {ev_turn, _} =
      events
      |> Enum.take(last_idx + 1)
      |> Enum.reduce({nil, 0}, fn
        %{type: :turn_started, turn_number: t}, {_cur, i} -> {t, i + 1}
        _, {cur, i} -> {cur, i + 1}
      end)

    same_turn? = is_nil(current_turn) or is_nil(ev_turn) or ev_turn == current_turn

    if same_turn? do
      List.update_at(events, last_idx, fn
        %{type: :declare_blockers, blockers: blks} = ev
        when is_list(blks) and blks != [] and not is_map_key(ev, :distinct_blockers) ->
          maybe_annotate_from_combat_pairs(ev, blks, combat_pairs)

        ev ->
          ev
      end)
    else
      events
    end
  end

  defp maybe_annotate_from_combat_pairs(ev, blks, combat_pairs) do
    has_anon? =
      Enum.any?(blks, fn entry ->
        case Map.get(entry, :blocker) do
          %{object_id: oid} when is_integer(oid) -> false
          oid when is_integer(oid) -> false
          _ -> not is_integer(Map.get(entry, :blocker_id))
        end
      end)

    ev_aids =
      blks
      |> Enum.map(fn entry ->
        case Map.get(entry, :attacker) do
          %{object_id: aid} when is_integer(aid) -> aid
          aid when is_integer(aid) -> aid
          _ -> nil
        end
      end)

    combat_aids = Enum.map(combat_pairs, &elem(&1, 1))
    combat_pair_set = MapSet.new(combat_pairs)

    known_pairs_match? =
      Enum.all?(blks, fn entry ->
        bid =
          case Map.get(entry, :blocker) do
            %{object_id: oid} when is_integer(oid) -> oid
            oid when is_integer(oid) -> oid
            _ -> Map.get(entry, :blocker_id)
          end

        aid =
          case Map.get(entry, :attacker) do
            %{object_id: id} when is_integer(id) -> id
            id when is_integer(id) -> id
            _ -> nil
          end

        is_nil(bid) or MapSet.member?(combat_pair_set, {bid, aid})
      end)

    if has_anon? and Enum.all?(ev_aids, &is_integer/1) and
         Enum.sort(ev_aids) == Enum.sort(combat_aids) and known_pairs_match? do
      distinct = combat_pairs |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length()
      Map.put(ev, :distinct_blockers, distinct)
    else
      ev
    end
  end

  @doc """
  Formats the full plain-text observation for `proj` using deck metadata and
  legal notepad state in `ctx`, plus `recent_events` (player-filtered).
  """
  @spec format_view(map(), map(), [map()]) :: String.t()
  def format_view(proj, ctx \\ %{}, recent_events \\ []) do
    me = proj.viewer_id
    other_ids = Enum.reject(proj.turn_order, &(&1 == me))
    player_order = if me in proj.turn_order, do: [me | other_ids], else: proj.turn_order

    resolved_recent =
      annotate_declare_blockers_from_combat(
        recent_events,
        Map.get(proj, :combat),
        Map.get(proj, :turn_number)
      )

    [
      format_matchup_block(proj, ctx, me, List.first(other_ids)),
      format_header(proj, me),
      format_players(proj, me),
      format_tactical_snapshot(proj, ctx, me, List.first(other_ids)),
      format_stack(proj.stack),
      format_combat(proj.combat, proj, me),
      format_battlefield(proj.battlefield, player_order, me),
      format_hand(Map.get(proj.players, me)),
      format_mulligan_hand_summary(proj, ctx, me),
      format_graveyards(proj),
      format_exile(Map.get(proj, :exile, []), player_order),
      format_known_opp_hand(Map.get(ctx, :known_opp_hand, [])),
      format_recent_plays(resolved_recent, ctx)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc """
  Returns a concise 1-line strategy description for a deck (by `id` or `source`).
  """
  @spec deck_strategy(map() | nil) :: String.t()
  def deck_strategy(nil), do: ""

  def deck_strategy(deck) when is_map(deck) do
    id = Map.get(deck, :id) || Map.get(deck, "id")
    Map.get(@deck_plans, id) || Map.get(deck, :source) || Map.get(deck, "source") || ""
  end

  @doc """
  Updates the legally tracked `known_opp_hand` list (multiset of card names) for
  `viewer_id` from newly observed player-filtered events (`viewer_events`).

  Adds a card name when a public/revealed opponent card moves to the opponent's
  hand (e.g. bounce from battlefield/graveyard/stack), and removes one copy when
  the opponent plays, casts, cycles, or discards that card name.
  """
  @spec update_known_opp_hand([String.t()], [map()], String.t()) :: [String.t()]
  def update_known_opp_hand(known, events, viewer_id)
      when is_list(known) and is_list(events) do
    Enum.reduce(events, known, &apply_known_event(&1, &2, viewer_id))
  end

  defp apply_known_event(
         %{type: :move_zone, to: {:hand, opp_id}, from: from, card: %{name: name}},
         known,
         viewer_id
       )
       when opp_id != viewer_id and is_binary(name) and name != "" do
    if public_source_zone?(from), do: known ++ [name], else: known
  end

  defp apply_known_event(
         %{type: type, player_id: opp_id} = ev,
         known,
         viewer_id
       )
       when opp_id != viewer_id and type in [:play_land, :cast_spell, :card_cycled] do
    case event_card_name(ev) do
      name when is_binary(name) -> List.delete(known, name)
      _ -> known
    end
  end

  defp apply_known_event(
         %{type: :move_zone, from: {:hand, opp_id}, to: to, card: %{name: name}},
         known,
         viewer_id
       )
       when opp_id != viewer_id and is_binary(name) and to != {:hand, opp_id} do
    List.delete(known, name)
  end

  defp apply_known_event(_ev, known, _viewer_id), do: known

  defp public_source_zone?(:battlefield), do: true
  defp public_source_zone?(:stack), do: true
  defp public_source_zone?(:exile), do: true
  defp public_source_zone?({:graveyard, _}), do: true
  defp public_source_zone?(_), do: false

  # --- Matchup & Open Top 8 Decklist Block ---

  defp format_matchup_block(proj, ctx, me, opp_id) do
    my_cards = Map.get(ctx, :deck_cards, [])
    opp_cards = Map.get(ctx, :opponent_deck_cards, [])

    if my_cards == [] and opp_cards == [] do
      ""
    else
      my_name = Map.get(ctx, :deck_name, "")
      my_plan = Map.get(ctx, :deck_strategy, "")
      opp_name = Map.get(ctx, :opponent_deck_name, "")
      opp_plan = Map.get(ctx, :opponent_deck_strategy, "")

      include_my_lib? = Map.get(ctx, :include_my_library?, true)
      include_opp_unseen? = Map.get(ctx, :include_opp_unseen?, true)
      my_line = format_my_deck_section(proj, me, my_name, my_plan, my_cards, include_my_lib?)

      opp_line =
        format_opp_deck_section(proj, opp_id, opp_name, opp_plan, opp_cards, include_opp_unseen?)

      guide = Map.get(ctx, :strategy_guide)

      guide_line =
        if is_binary(guide) and String.trim(guide) != "",
          do: "  Matchup coaching: " <> String.trim(guide),
          else: ""

      lines = Enum.reject([my_line, opp_line, guide_line], &(&1 == ""))

      if lines == [],
        do: "",
        else: "TOURNAMENT MATCHUP (Open Top 8 Decklists):\n" <> Enum.join(lines, "\n")
    end
  end

  defp format_my_deck_section(_proj, _me, "", "", [], _include_lib?), do: ""

  defp format_my_deck_section(proj, me, name, plan, deck_cards, include_lib?) do
    header = "  Your deck (#{name}): #{plan}" |> String.trim()

    if deck_cards == [] or not include_lib? do
      header
    else
      seen = my_seen_card_counts(proj, me)
      remaining = subtract_counts(deck_cards, seen)
      lib_n = get_in(proj, [:players, me, :library, :count]) || total_count(remaining)

      "#{header}\n    Remaining in your library (~#{lib_n}): #{format_compact_decklist(remaining)}"
    end
  end

  defp format_opp_deck_section(_proj, nil, _name, _plan, _cards, _inc), do: ""
  defp format_opp_deck_section(_proj, _opp, "", "", [], _inc), do: ""

  defp format_opp_deck_section(proj, opp_id, name, plan, deck_cards, include_unseen?) do
    header = "  Opponent deck (#{name}): #{plan}" |> String.trim()

    if deck_cards == [] or not include_unseen? do
      header
    else
      seen = opp_public_card_counts(proj, opp_id)
      unseen = subtract_counts(deck_cards, seen)
      unseen_n = total_count(unseen)

      "#{header}\n    Opponent unseen (hand+library, ~#{unseen_n}): #{format_compact_decklist(unseen)}"
    end
  end

  defp my_seen_card_counts(proj, me) do
    hand =
      case get_in(proj, [:players, me, :hand]) do
        list when is_list(list) -> list
        _ -> []
      end

    gy = get_in(proj, [:players, me, :graveyard]) || []
    bf = Enum.filter(proj.battlefield || [], &owned_non_token?(&1, me))
    stack = Enum.filter(proj.stack || [], &owned_non_token?(&1, me))
    exile = Enum.filter(Map.get(proj, :exile, []), &owned_non_token?(&1, me))

    count_card_names(hand ++ gy ++ bf ++ stack ++ exile)
  end

  defp opp_public_card_counts(proj, opp_id) do
    gy = get_in(proj, [:players, opp_id, :graveyard]) || []
    bf = Enum.filter(proj.battlefield || [], &owned_non_token?(&1, opp_id))
    stack = Enum.filter(proj.stack || [], &owned_non_token?(&1, opp_id))
    exile = Enum.filter(Map.get(proj, :exile, []), &owned_face_up_non_token?(&1, opp_id))

    count_card_names(gy ++ bf ++ stack ++ exile)
  end

  defp owned_non_token?(obj, pid) do
    owner = Map.get(obj, :owner_id) || Map.get(obj, :controller_id)
    owner == pid and Map.get(obj, :kind) != :token and Map.get(obj, :kind) != :ability
  end

  defp owned_face_up_non_token?(obj, pid) do
    owned_non_token?(obj, pid) and not Map.get(obj, :face_down?, false) and
      not Map.get(obj, :hidden?, false)
  end

  defp count_card_names(objs) do
    Enum.reduce(objs, %{}, fn obj, acc ->
      case Map.get(obj, :name) do
        name when is_binary(name) and name != "" -> Map.update(acc, name, 1, &(&1 + 1))
        _ -> acc
      end
    end)
  end

  defp subtract_counts(deck_cards, seen_counts) do
    deck_cards
    |> Enum.map(fn %{card: name, count: n} ->
      left = max(n - Map.get(seen_counts, name, 0), 0)
      {name, left}
    end)
    |> Enum.filter(fn {_name, left} -> left > 0 end)
  end

  defp total_count(pairs), do: Enum.reduce(pairs, 0, fn {_n, c}, acc -> acc + c end)

  @plain_mana_lands MapSet.new([
                      "Plains",
                      "Island",
                      "Swamp",
                      "Mountain",
                      "Forest",
                      "Adarkar Wastes",
                      "Battlefield Forge",
                      "Brushland",
                      "Caves of Koilos",
                      "Karplusan Forest",
                      "Llanowar Wastes",
                      "Shivan Reef",
                      "Coastal Tower",
                      "Dragonskull Summit",
                      "Glacial Fortress",
                      "Godless Shrine",
                      "Mystic Monastery",
                      "Rootbound Crag",
                      "Sacred Foundry",
                      "Sandsteppe Citadel",
                      "Savage Lands",
                      "Sejiri Refuge",
                      "Stomping Ground",
                      "Temple Garden",
                      "Temple of Enlightenment",
                      "Temple of Epiphany",
                      "Temple of Malady",
                      "Temple of Plenty",
                      "Temple of Silence",
                      "Temple of Triumph"
                    ])

  defp format_compact_decklist([]), do: "(none)"

  defp format_compact_decklist(pairs) do
    {plain_lands, other_cards} =
      Enum.split_with(pairs, fn {name, _c} -> MapSet.member?(@plain_mana_lands, name) end)

    if length(plain_lands) >= 2 do
      land_total = total_count(plain_lands)
      formatted = Enum.map(other_cards, fn {name, count} -> "#{count}x #{name}" end)
      Enum.join(formatted ++ ["#{land_total}x lands"], ", ")
    else
      Enum.map_join(pairs, ", ", fn {name, count} -> "#{count}x #{name}" end)
    end
  end

  # --- Universal Tactical Snapshot & Opening-Hand Mulligan Summary ---

  defp format_tactical_snapshot(proj, ctx, me, opp_id) do
    if Map.get(ctx, :tactical_snapshot?, false) and Map.get(proj, :turn_number, 0) > 0 and
         is_binary(opp_id) do
      bf = Map.get(proj, :battlefield, [])
      {my_cr, my_pwr, my_untr_eq} = board_creature_summary(bf, me)
      {opp_cr, opp_pwr, _} = board_creature_summary(bf, opp_id)
      my_life = get_in(proj, [:players, me, :life]) || 0
      opp_life = get_in(proj, [:players, opp_id, :life]) || 0

      clock_parts =
        []
        |> then(
          &if(my_pwr > 0 and opp_life > 0,
            do: &1 ++ ["your clock=#{ceil_div(opp_life, my_pwr)}T"],
            else: &1
          )
        )
        |> then(
          &if(opp_pwr > 0 and my_life > 0,
            do: &1 ++ ["opp clock=#{ceil_div(my_life, opp_pwr)}T"],
            else: &1
          )
        )

      clock_str = if clock_parts == [], do: "", else: " | " <> Enum.join(clock_parts, ", ")

      eq_str =
        if my_untr_eq > 0 and my_cr > 0,
          do: " | #{my_untr_eq} unequipped Equipment",
          else: ""

      "TACTICAL: Board power YOU=#{my_pwr} (#{my_cr} cr) vs OPP=#{opp_pwr} (#{opp_cr} cr)#{clock_str}#{eq_str}"
    else
      ""
    end
  end

  defp board_creature_summary(bf, pid) do
    Enum.reduce(bf, {0, 0, 0}, fn obj, {cr, pwr, eq} ->
      if obj.controller_id == pid do
        types = Map.get(obj, :types, [])
        subtypes = Map.get(obj, :subtypes, [])

        cond do
          :creature in types ->
            p = if is_integer(Map.get(obj, :power)), do: max(obj.power, 0), else: 0
            {cr + 1, pwr + p, eq}

          "Equipment" in subtypes and is_nil(Map.get(obj, :attached_to)) ->
            {cr, pwr, eq + 1}

          true ->
            {cr, pwr, eq}
        end
      else
        {cr, pwr, eq}
      end
    end)
  end

  defp ceil_div(a, b) when b > 0, do: div(a + b - 1, b)

  defp format_mulligan_hand_summary(proj, ctx, me) do
    if Map.get(ctx, :mulligan_summary?, false) and Map.get(proj, :turn_number, 0) == 0 do
      case get_in(proj, [:players, me, :hand]) do
        hand when is_list(hand) and hand != [] ->
          {lands, spells} = Enum.split_with(hand, &(:land in Map.get(&1, :types, [])))
          n_lands = length(lands)
          n_cards = length(hand)

          {land_colors, taplands} = summarize_hand_lands(lands)

          {needed_colors, early_spells, castable_early, castable_one_drops} =
            summarize_hand_spells(spells, land_colors)

          missing =
            MapSet.difference(needed_colors, land_colors) |> MapSet.to_list() |> Enum.sort()

          color_str =
            if MapSet.size(land_colors) == 0,
              do: "none",
              else: land_colors |> MapSet.to_list() |> Enum.sort() |> Enum.join("/")

          tap_str = if taplands > 0, do: " (#{taplands} enter tapped)", else: ""

          miss_str =
            if missing != [],
              do: " | MISSING early colors: #{Enum.join(missing, "/")}",
              else: ""

          flag =
            cond do
              n_lands == 0 ->
                " [ALERT: 0 LANDS — MULLIGAN!]"

              n_lands == 1 and n_cards >= 7 and castable_one_drops < 2 ->
                " [WARNING: 1-land 7-card hand with few 1-drops — usually MULLIGAN]"

              n_lands >= 5 and n_cards >= 7 and early_spells == 0 ->
                " [WARNING: mana flood (#{n_lands} lands, 0 early plays) — consider MULLIGAN]"

              missing != [] and early_spells >= 1 and castable_early == 0 and n_cards >= 7 ->
                " [WARNING: color-screwed (0 castable T1-T2 spells) — consider MULLIGAN]"

              true ->
                ""
            end

          "OPENING HAND SUMMARY: #{n_lands}/#{n_cards} lands#{tap_str} (produces: #{color_str}) | " <>
            "T1-T2 spells: #{early_spells} (#{castable_early} castable on colors)#{miss_str}#{flag}"

        _ ->
          ""
      end
    else
      ""
    end
  end

  defp summarize_hand_lands(lands) do
    Enum.reduce(lands, {MapSet.new(), 0}, fn land, {colors, taps} ->
      abs = Map.get(land, :abilities, [])
      text = Enum.map_join(abs, " ", &to_string(Map.get(&1, :text, "")))
      down = String.downcase(text)
      subtypes = Map.get(land, :subtypes, [])

      tapped? =
        String.contains?(down, "enters tapped") or
          String.contains?(down, "enters the battlefield tapped")

      found =
        MapSet.new()
        |> then(
          &if("Plains" in subtypes or String.contains?(text, "{W}"),
            do: MapSet.put(&1, "W"),
            else: &1
          )
        )
        |> then(
          &if("Island" in subtypes or String.contains?(text, "{U}"),
            do: MapSet.put(&1, "U"),
            else: &1
          )
        )
        |> then(
          &if("Swamp" in subtypes or String.contains?(text, "{B}"),
            do: MapSet.put(&1, "B"),
            else: &1
          )
        )
        |> then(
          &if("Mountain" in subtypes or String.contains?(text, "{R}"),
            do: MapSet.put(&1, "R"),
            else: &1
          )
        )
        |> then(
          &if("Forest" in subtypes or String.contains?(text, "{G}"),
            do: MapSet.put(&1, "G"),
            else: &1
          )
        )
        |> then(
          &if(String.contains?(down, "any color"),
            do: MapSet.union(&1, MapSet.new(["W", "U", "B", "R", "G"])),
            else: &1
          )
        )

      {MapSet.union(colors, found), taps + if(tapped?, do: 1, else: 0)}
    end)
  end

  defp summarize_hand_spells(spells, land_colors) do
    Enum.reduce(spells, {MapSet.new(), 0, 0, 0}, fn sp, {needed, early, castable, one_drops} ->
      cost = Map.get(sp, :mana_cost) || %{}

      sp_colors =
        [:W, :U, :B, :R, :G]
        |> Enum.filter(&(Map.get(cost, &1, 0) > 0))
        |> Enum.map(&Atom.to_string/1)
        |> MapSet.new()

      mv =
        Enum.reduce(cost, 0, fn
          {:X, _}, acc -> acc
          {_k, n}, acc when is_integer(n) -> acc + n
          _, acc -> acc
        end)

      is_early? = mv <= 2
      is_castable? = is_early? and MapSet.subset?(sp_colors, land_colors)
      is_one_drop? = mv <= 1 and MapSet.subset?(sp_colors, land_colors)
      next_needed = if mv <= 3, do: MapSet.union(needed, sp_colors), else: needed

      {next_needed, early + if(is_early?, do: 1, else: 0),
       castable + if(is_castable?, do: 1, else: 0), one_drops + if(is_one_drop?, do: 1, else: 0)}
    end)
  end

  # --- Header & Untapped Mana Colors ---

  defp format_header(proj, me) do
    mana_summary = format_untapped_mana(proj, me)
    turn_tag = format_turn_tag(proj, me)
    phase_str = format_phase_step(proj.phase, proj.step)

    "GAME STATE | You: #{me} | #{turn_tag} | " <>
      "Phase: #{phase_str} | Active: #{proj.active_player_id} | " <>
      "Priority: #{inspect(proj.priority_player_id)} | Untapped mana: #{mana_summary}"
  end

  defp format_turn_tag(%{turn_number: 0, turn_order: [first | _]}, me) do
    seat_role = if first == me, do: "on the PLAY", else: "on the DRAW"
    "Turn 0 (Pregame, #{seat_role})"
  end

  defp format_turn_tag(%{turn_number: t, active_player_id: active}, me)
       when is_integer(t) and t > 0 do
    owner =
      cond do
        active == me -> "YOUR TURN"
        is_nil(active) -> "pregame"
        true -> "OPPONENT'S TURN"
      end

    "Turn #{t} (#{owner})"
  end

  defp format_turn_tag(%{turn_number: t}, _me), do: "Turn #{t}"

  defp format_phase_step(phase, nil), do: "#{phase}"
  defp format_phase_step(phase, step) when phase == step, do: "#{phase}"
  defp format_phase_step(phase, step), do: "#{phase}/#{step}"

  @doc """
  Summarizes total untapped regular mana sources, exact available colors (marking
  painland colors with `*`), and any separate sacrifice-for-mana or tribal tap
  mana sources (such as `Skirk Prospector`, `Elvish Archdruid`, or
  `Heritage Druid`) for `player_id`.
  """
  @spec format_untapped_mana(map(), String.t()) :: String.t()
  def format_untapped_mana(proj, player_id) do
    %{regular_total: total, fixed: fixed, flex: flex, sac: sac, bonus: bonus} =
      analyze_mana_sources(proj, player_id)

    detail = format_mana_detail(fixed, flex)
    pain_note = if String.contains?(detail, "*"), do: ", *=1 life", else: ""
    base = if detail == "", do: "#{total}", else: "#{total} (#{detail}#{pain_note})"
    bonus_note = format_bonus_mana_note(bonus)
    sac_note = format_sac_mana_note(sac)
    base <> bonus_note <> sac_note
  end

  @doc """
  Analyzes regular (non-sacrifice) untapped mana sources, painland-only colored
  sources, multi-mana tribal sources (`Elvish Archdruid`, `Heritage Druid`), and
  sacrifice-for-mana permanents for `player_id`.
  """
  @spec analyze_mana_sources(map(), String.t()) :: map()
  def analyze_mana_sources(proj, player_id) do
    pool = get_in(proj, [:players, player_id, :mana_pool]) || %{}

    {pool_total, init_fixed} =
      Enum.reduce(pool, {0, %{}}, fn {k, v}, {tot, acc} ->
        if is_integer(v) and v > 0,
          do: {tot + v, Map.update(acc, to_string(k), v, &(&1 + v))},
          else: {tot, acc}
      end)

    my_bf =
      proj
      |> Map.get(:battlefield, [])
      |> Enum.filter(&(&1.controller_id == player_id))

    subtype_counts =
      Enum.reduce(my_bf, %{}, fn obj, acc ->
        Enum.reduce(Map.get(obj, :subtypes, []), acc, fn st, m ->
          Map.update(m, String.downcase(st), 1, &(&1 + 1))
        end)
      end)

    untapped_subtype_counts =
      my_bf
      |> Enum.reject(&Map.get(&1, :tapped?, false))
      |> Enum.reduce(%{}, fn obj, acc ->
        Enum.reduce(Map.get(obj, :subtypes, []), acc, fn st, m ->
          Map.update(m, String.downcase(st), 1, &(&1 + 1))
        end)
      end)

    counts_ctx = %{all: subtype_counts, untapped: untapped_subtype_counts}

    Enum.reduce(
      my_bf,
      %{
        regular_total: pool_total,
        fixed: init_fixed,
        flex: [],
        free_by_color: init_fixed,
        sac: [],
        bonus: [],
        bonus_total: 0
      },
      &classify_mana_permanent(&1, &2, counts_ctx)
    )
  end

  defp classify_mana_permanent(obj, acc, counts_ctx) do
    tapped? = Map.get(obj, :tapped?, false)

    {regular_syms, free_syms, yield, sac_syms, bonus_entries} =
      permanent_mana_profile(obj, tapped?, counts_ctx)

    acc
    |> maybe_add_regular_source(regular_syms, free_syms, yield)
    |> maybe_add_sac_source(obj, sac_syms)
    |> maybe_add_bonus_sources(bonus_entries)
  end

  defp maybe_add_regular_source(acc, [], _free_syms, _yield), do: acc
  defp maybe_add_regular_source(acc, _regular_syms, _free_syms, yield) when yield <= 0, do: acc

  defp maybe_add_regular_source(acc, regular_syms, free_syms, yield) do
    next_free =
      Enum.reduce(free_syms, acc.free_by_color, fn sym, m ->
        Map.update(m, sym, yield, &(&1 + yield))
      end)

    case regular_syms do
      [single] ->
        %{
          acc
          | regular_total: acc.regular_total + yield,
            fixed: Map.update(acc.fixed, single, yield, &(&1 + yield)),
            free_by_color: next_free
        }

      multi ->
        entry = Enum.join(multi, "/")

        %{
          acc
          | regular_total: acc.regular_total + yield,
            flex: List.duplicate(entry, yield) ++ acc.flex,
            free_by_color: next_free
        }
    end
  end

  defp maybe_add_sac_source(acc, _obj, []), do: acc

  defp maybe_add_sac_source(acc, obj, sac_syms) do
    name = Map.get(obj, :name) || "mana source"
    %{acc | sac: [{name, sac_syms} | acc.sac]}
  end

  defp maybe_add_bonus_sources(acc, []), do: acc

  defp maybe_add_bonus_sources(acc, entries) do
    extra = Enum.reduce(entries, 0, fn {_label, amt}, sum -> sum + amt end)
    %{acc | bonus: entries ++ acc.bonus, bonus_total: acc.bonus_total + extra}
  end

  defp permanent_mana_profile(obj, tapped?, counts_ctx) do
    subtypes = Map.get(obj, :subtypes, [])
    abilities = Map.get(obj, :abilities, [])
    sick? = :creature in Map.get(obj, :types, []) and Map.get(obj, :summoning_sick?, false)
    from_subtypes = if tapped?, do: [], else: basic_land_colors(subtypes)

    {ab_regular, ab_free, ab_yield, ab_sac, ab_bonus} =
      Enum.reduce(
        abilities,
        {[], [], 1, [], []},
        &accumulate_ability_mana(&1, &2, obj, tapped?, sick?, counts_ctx)
      )

    projected = if tapped? or sick?, do: [], else: Map.get(obj, :repeatable_mana_colors, [])

    {ab_regular, ab_free} =
      if projected == [] do
        {ab_regular, ab_free}
      else
        colors = if :any in projected, do: ["any"], else: Enum.map(projected, &to_string/1)
        regular = Enum.map(colors, fn c -> if (c <> "*") in ab_regular, do: c <> "*", else: c end)
        {regular, Enum.reject(regular, &String.ends_with?(&1, "*"))}
      end

    merged_regular = merge_free_and_pain_symbols(from_subtypes ++ ab_free, ab_regular)
    merged_free = Enum.uniq(from_subtypes ++ ab_free)

    {merged_regular, merged_free, ab_yield, ab_sac |> Enum.uniq() |> sort_mana_symbols(),
     ab_bonus}
  end

  defp accumulate_ability_mana(
         ab,
         {r_acc, f_acc, y_acc, s_acc, b_acc},
         obj,
         tapped?,
         sick?,
         counts_ctx
       ) do
    text = Map.get(ab, :text) || ""

    cond do
      sacrifice_mana_ability?(text) ->
        {r_acc, f_acc, y_acc, s_acc ++ extract_ability_mana_colors(text, false), b_acc}

      group_tap_mana_ability?(text) ->
        bonus = compute_group_tap_bonus(obj, text, counts_ctx)
        {r_acc, f_acc, y_acc, s_acc, bonus ++ b_acc}

      tapped? or (sick? and tap_cost_ability?(text)) ->
        {r_acc, f_acc, y_acc, s_acc, b_acc}

      true ->
        pain? = pain_mana_ability?(text)
        syms = extract_ability_mana_colors(text, pain?)
        free = if pain?, do: [], else: syms
        ab_yield = compute_ability_mana_yield(text, counts_ctx)
        {r_acc ++ syms, f_acc ++ free, max(y_acc, ab_yield), s_acc, b_acc}
    end
  end

  defp group_tap_mana_ability?(text) do
    down = String.downcase(text)
    String.contains?(down, "tap three untapped ") and String.contains?(text, "Add {")
  end

  defp compute_group_tap_bonus(obj, text, %{untapped: untapped_map}) do
    case Regex.run(~r/Tap three untapped ([A-Za-z]+) you control: Add ((?:\{[WUBRGC]\})+)/i, text) do
      [_, raw_sub, mana_str] ->
        sub_key = normalize_plural_subtype(raw_sub)
        untapped_n = Map.get(untapped_map, sub_key, 0)
        groups = div(untapped_n, 3)

        if groups > 0 do
          per_group = length(scan_mana_symbols(mana_str))
          total = groups * per_group
          name = Map.get(obj, :name) || "group tap"
          [{"#{total} via #{name} (#{untapped_n} untapped #{raw_sub})", total}]
        else
          []
        end

      _ ->
        []
    end
  end

  defp compute_ability_mana_yield(text, %{all: subtype_map}) do
    case Regex.run(~r/Add (two|three|four|five) mana of/i, text) do
      [_, count] ->
        Map.fetch!(%{"two" => 2, "three" => 3, "four" => 4, "five" => 5}, String.downcase(count))

      nil ->
        compute_symbol_yield(text, subtype_map)
    end
  end

  defp compute_symbol_yield(text, subtype_map) do
    case Regex.run(~r/Add \{[WUBRGC]\} for each ([A-Za-z]+) you control/i, text) do
      [_, raw_sub] ->
        Map.get(subtype_map, String.downcase(raw_sub), 1)

      _ ->
        # Handle fixed multi-mana like "Add {G}{G}" or "Add {C}{C}" (without "or")
        case Regex.run(~r/Add ((?:\{[WUBRGC]\}){2,})\./, text) do
          [_, syms] -> length(scan_mana_symbols(syms))
          _ -> 1
        end
    end
  end

  defp normalize_plural_subtype(raw) do
    down = String.downcase(raw)

    cond do
      String.ends_with?(down, "ves") -> String.replace_suffix(down, "ves", "f")
      String.ends_with?(down, "s") -> String.trim_trailing(down, "s")
      true -> down
    end
  end

  defp format_bonus_mana_note([]), do: ""

  defp format_bonus_mana_note(entries) do
    # Deduplicate identical Heritage Druid notes when multiple copies are on board
    unique_labels = entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    " (+ tap mana: #{Enum.join(unique_labels, ", ")})"
  end

  defp merge_free_and_pain_symbols(free_syms, all_syms) do
    free_set = MapSet.new(free_syms)

    all_syms
    |> Enum.reject(fn sym ->
      String.ends_with?(sym, "*") and MapSet.member?(free_set, String.trim_trailing(sym, "*"))
    end)
    |> then(&(free_syms ++ &1))
    |> Enum.uniq()
    |> sort_mana_symbols()
  end

  defp sacrifice_mana_ability?(text) do
    case String.split(text, ":", parts: 2) do
      [cost, effect] ->
        String.contains?(String.downcase(cost), "sacrifice ") and
          (String.contains?(effect, "Add {") or String.contains?(effect, "Add one mana"))

      _ ->
        false
    end
  end

  defp tap_cost_ability?(text) do
    case String.split(text, ":", parts: 2) do
      [cost, _] -> String.contains?(cost, "{T}")
      _ -> false
    end
  end

  defp pain_mana_ability?(text) do
    down = String.downcase(text)

    String.contains?(down, "deals 1 damage to you") or
      String.contains?(down, "lose 1 life") or
      String.contains?(down, "pay 1 life")
  end

  defp basic_land_colors(subtypes) do
    mapping = %{
      "Plains" => "W",
      "Island" => "U",
      "Swamp" => "B",
      "Mountain" => "R",
      "Forest" => "G"
    }

    Enum.flat_map(subtypes, fn st ->
      case Map.fetch(mapping, st) do
        {:ok, c} -> [c]
        :error -> []
      end
    end)
  end

  defp extract_ability_mana_colors(text, pain?) do
    raw =
      cond do
        Regex.match?(
          ~r/\badd [^.]*mana of (?:any (?:one )?(?:color|type)|the chosen color)/i,
          text
        ) ->
          ["any"]

        String.contains?(text, "Add {") ->
          ~r/Add[^.]*\{([WUBRGC])\}/
          |> Regex.scan(text)
          |> Enum.flat_map(&scan_mana_symbols(hd(&1)))

        true ->
          []
      end

    if pain?, do: Enum.map(raw, &(&1 <> "*")), else: raw
  end

  defp scan_mana_symbols(fragment) do
    ~r/\{([WUBRGC])\}/ |> Regex.scan(fragment) |> Enum.map(fn [_, sym] -> sym end)
  end

  defp sort_mana_symbols(syms) do
    order = %{"W" => 1, "U" => 2, "B" => 3, "R" => 4, "G" => 5, "C" => 6, "any" => 7}

    Enum.sort_by(syms, fn sym ->
      base = String.trim_trailing(sym, "*")
      {Map.get(order, base, 9), if(String.ends_with?(sym, "*"), do: 1, else: 0)}
    end)
  end

  defp format_mana_detail(fixed, flex) do
    order = ["W", "W*", "U", "U*", "B", "B*", "R", "R*", "G", "G*", "C", "C*", "any", "any*"]

    fixed_str =
      order
      |> Enum.flat_map(fn sym ->
        case Map.get(fixed, sym, 0) do
          n when n > 0 -> ["#{n}#{sym}"]
          _ -> []
        end
      end)
      |> Enum.join(" ")

    flex_str =
      flex
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.map_join(", ", fn {combo, n} ->
        if(n > 1, do: "#{n}x[#{combo}]", else: "[#{combo}]")
      end)

    [fixed_str, flex_str]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" + ")
  end

  defp format_sac_mana_note([]), do: ""

  defp format_sac_mana_note(sac_list) do
    summary =
      sac_list
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.map_join(", ", fn {{name, syms}, n} ->
        sym_str = Enum.join(syms, "/")
        qty = if n > 1, do: "#{n}x ", else: ""
        "#{qty}#{sym_str} via #{name}"
      end)

    " (+ sacrifice mana: #{summary})"
  end

  # --- Standard Zones (Players, Stack, Combat, Battlefield, Hand, Graveyards, Exile) ---

  defp format_players(proj, me) do
    lines =
      Enum.map(proj.turn_order, fn pid ->
        p = Map.fetch!(proj.players, pid)
        tag = if pid == me, do: "#{pid} (YOU)", else: "#{pid} (OPP)"
        hand_n = if is_list(p.hand), do: length(p.hand), else: Map.get(p.hand, :count, 0)
        lib_n = Map.get(p.library, :count, 0)
        gy_n = length(p.graveyard)
        mana = format_mana_pool(p.mana_pool)
        opp_mana = if pid != me, do: " untapped=#{format_untapped_mana(proj, pid)}", else: ""
        counters = if map_size(p.counters) > 0, do: " counters=#{inspect(p.counters)}", else: ""
        emblems = if p.emblems != [], do: " emblems=#{Enum.join(p.emblems, ", ")}", else: ""
        lost = if Map.get(p, :lost?, false), do: " [LOST]", else: ""

        "  #{tag}: life=#{p.life} hand=#{hand_n} lib=#{lib_n} gy=#{gy_n}#{mana}#{opp_mana}#{counters}#{emblems}#{lost}"
      end)

    "PLAYERS:\n" <> Enum.join(lines, "\n")
  end

  defp format_mana_pool(pool) when map_size(pool) == 0, do: ""

  defp format_mana_pool(pool) do
    str =
      pool
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join("", fn {k, v} -> "#{v}#{k}" end)

    " mana=#{str}"
  end

  defp format_stack([]), do: ""

  defp format_stack(stack) do
    lines =
      stack
      |> Enum.with_index(1)
      |> Enum.map(fn {obj, idx} ->
        info = Map.get(obj, :stack_info, %{})
        name = obj.name || Map.get(info, :source_name) || "Ability"
        targets = format_stack_targets(Map.get(info, :targets, []))
        text = Map.get(info, :rules_text) || Map.get(info, :text) || compact_abilities(obj)
        suffix = if text == "", do: "", else: " — #{text}"
        "  #{idx}. [##{obj.object_id}] #{name} (ctrl=#{obj.controller_id})#{targets}#{suffix}"
      end)

    "STACK (top first):\n" <> Enum.join(lines, "\n")
  end

  defp format_stack_targets([]), do: ""

  defp format_stack_targets(targets) when is_list(targets) do
    rendered =
      Enum.map_join(targets, ", ", fn
        %{player_id: pid} -> "player #{pid}"
        %{object_id: oid, name: name} -> "#{name || "obj"} ##{oid}"
        {:player, pid} -> "player #{pid}"
        {:object, oid} -> "##{oid}"
        other -> inspect(other)
      end)

    " -> [#{rendered}]"
  end

  defp format_stack_targets(_), do: ""

  defp format_combat(nil, _proj, _me), do: ""

  defp format_combat(combat, proj, me) when is_map(combat) do
    attackers = Map.get(combat, :attackers, [])

    if attackers == [] do
      ""
    else
      by_id = StateFormatter.index_objects(proj)
      lines = Enum.map(attackers, &format_attacker_line(&1, by_id, me))
      "COMBAT:\n" <> Enum.join(lines, "\n")
    end
  end

  defp format_attacker_line(atk, by_id, me) do
    aid = Map.get(atk, :attacker_id) || Map.get(atk, :object_id)
    a_label = StateFormatter.short_obj_label(Map.get(by_id, aid), aid)
    target = Map.get(atk, :defending) || Map.get(atk, :target)
    t_str = format_combat_target(target, by_id, me)
    blockers = atk[:blocked_by] || atk[:blockers] || []

    b_str =
      cond do
        blockers != [] -> format_blocker_list(blockers, by_id)
        atk[:blocked?] -> "blocked"
        atk[:unblocked?] == false -> "blocks pending"
        true -> "unblocked"
      end

    "  #{a_label} -> #{t_str} (#{b_str})"
  end

  defp format_combat_target(%{kind: :player, player_id: pid}, _by_id, me),
    do: format_player_tag(pid, me)

  defp format_combat_target({:player, pid}, _by_id, me),
    do: format_player_tag(pid, me)

  defp format_combat_target(%{object_id: oid}, by_id, _me) when is_integer(oid),
    do: StateFormatter.short_obj_label(Map.get(by_id, oid), oid)

  defp format_combat_target({kind, oid}, by_id, _me)
       when kind in [:planeswalker, :object] and is_integer(oid),
       do: StateFormatter.short_obj_label(Map.get(by_id, oid), oid)

  defp format_combat_target(pid, _by_id, me) when is_binary(pid) or is_atom(pid),
    do: format_player_tag(pid, me)

  defp format_combat_target(other, _by_id, _me), do: inspect(other)

  defp format_player_tag(pid, me) do
    if pid == me, do: "#{pid} (YOU)", else: "#{pid} (OPP)"
  end

  defp format_blocker_list(blockers, by_id) do
    "blocked by " <>
      Enum.map_join(blockers, ", ", &StateFormatter.short_obj_label(Map.get(by_id, &1), &1))
  end

  defp format_battlefield(bf, player_order, me) do
    grouped = Enum.group_by(bf, & &1.controller_id)

    sections =
      Enum.map(player_order, fn pid ->
        objs = Map.get(grouped, pid, [])

        {lands, nonlands} =
          Enum.split_with(objs, &(:land in &1.types and :creature not in &1.types))

        land_summary = summarize_lands(lands)
        nonland_lines = Enum.map(nonlands, &("    " <> format_object(&1, true)))

        body =
          ([land_summary] ++ nonland_lines)
          |> Enum.reject(&(&1 == ""))
          |> Enum.join("\n")

        body = if body == "", do: "    (empty)", else: body
        tag = if pid == me, do: "YOU", else: "OPP"
        "  #{pid} (#{tag}):\n" <> body
      end)

    "BATTLEFIELD:\n" <> Enum.join(sections, "\n")
  end

  defp summarize_lands([]), do: ""

  defp summarize_lands(lands) do
    {simple, special} = Enum.split_with(lands, &compact_mana_land?/1)

    simple_str = format_simple_lands(simple)
    special_lines = Enum.map(special, &("    " <> format_object(&1, true)))
    Enum.reject([simple_str | special_lines], &(&1 == "")) |> Enum.join("\n")
  end

  defp compact_mana_land?(l) do
    map_size(l.counters) == 0 and is_nil(l.attached_to) and
      :artifact not in Map.get(l, :types, []) and
      (:basic in l.supertypes or pure_mana_nonbasic_land?(l))
  end

  defp pure_mana_nonbasic_land?(l) do
    abs = Map.get(l, :abilities, [])
    kws = Map.get(l, :keywords, [])

    kws == [] and
      abs != [] and
      Enum.all?(abs, fn ab ->
        text = Map.get(ab, :text) || ""
        down = String.downcase(text)

        String.contains?(text, "Add {") or
          String.contains?(text, "Add one mana") or
          String.contains?(down, "enters tapped") or
          String.contains?(down, "enters, scry") or
          String.contains?(down, "enters, you gain") or
          String.contains?(down, "enters, you may pay 2 life") or
          String.starts_with?(down, "cycling")
      end)
  end

  defp format_simple_lands([]), do: ""

  defp format_simple_lands(simple) do
    grouped =
      simple
      |> Enum.group_by(fn l -> {l.name, l.tapped?, land_color_tag(l)} end)
      |> Enum.sort()
      |> Enum.map_join(", ", &format_land_group/1)

    "    Lands: #{grouped}"
  end

  defp land_color_tag(l) do
    if :basic in l.supertypes do
      ""
    else
      {syms, _free, _yield, _sac, _bonus} =
        permanent_mana_profile(l, false, %{all: %{}, untapped: %{}})

      if syms == [], do: "", else: ", " <> Enum.join(syms, "/")
    end
  end

  defp format_land_group({{name, tapped?, color_tag}, list}) do
    "#{length(list)}x #{name}(#{if(tapped?, do: "t", else: "u")}#{color_tag})"
  end

  defp format_hand(%{hand: hand}) when is_list(hand) do
    if hand == [] do
      "YOUR HAND: (empty)"
    else
      lines = Enum.map(hand, &("  " <> format_object(&1, false)))
      "YOUR HAND:\n" <> Enum.join(lines, "\n")
    end
  end

  defp format_hand(_), do: ""

  @doc """
  Formats a single card/permanent with generous ability text (up to
  `#{@max_ability_text_len}` chars) so multi-ability planeswalkers and
  equipment are never truncated.
  """
  @spec format_object(map(), boolean()) :: String.t()
  def format_object(obj, on_bf?) do
    name = obj.name || "Face-down"
    cost = format_obj_cost(Map.get(obj, :mana_cost))
    types = format_obj_types(obj)
    pt = format_obj_stats(obj)
    flags = format_obj_flags(obj, on_bf?)
    text = compact_abilities(obj, on_bf?)
    suffix = if text == "", do: "", else: " — #{text}"
    "[##{obj.object_id}] #{name}#{cost} (#{types}#{pt})#{flags}#{suffix}"
  end

  defp format_obj_cost(nil), do: ""

  defp format_obj_cost(mc) when is_map(mc) do
    case ManaCost.format(mc) do
      "" -> ""
      s -> " #{s}"
    end
  end

  defp format_obj_cost(_), do: ""

  defp format_obj_types(obj) do
    base = Enum.map_join(Map.get(obj, :types, []), " ", &Atom.to_string/1)

    case Map.get(obj, :subtypes, []) do
      [] -> base
      subs when length(subs) > 12 -> "#{base} - All Creature Types"
      subs -> "#{base} - #{Enum.join(subs, " ")}"
    end
  end

  defp format_obj_stats(obj) do
    cond do
      not is_nil(Map.get(obj, :power)) and not is_nil(Map.get(obj, :toughness)) ->
        " #{obj.power}/#{obj.toughness}"

      not is_nil(Map.get(obj, :loyalty)) ->
        " loyalty=#{obj.loyalty}"

      not is_nil(Map.get(obj, :defense)) ->
        " def=#{obj.defense}"

      true ->
        ""
    end
  end

  defp format_obj_flags(obj, on_bf?) do
    parts =
      []
      |> maybe_add_flag(on_bf? and Map.get(obj, :tapped?, false), "TAPPED")
      |> maybe_add_flag(on_bf? and Map.get(obj, :summoning_sick?, false), "sick")
      |> maybe_add_flag(
        on_bf? and Map.get(obj, :damage_marked, 0) > 0,
        "dmg=#{obj.damage_marked}"
      )
      |> maybe_add_face_up_flag(on_bf?, obj)
      |> maybe_add_flag(
        map_size(Map.get(obj, :counters, %{})) > 0,
        "ctr=#{format_obj_counters(Map.get(obj, :counters, %{}))}"
      )
      |> maybe_add_flag(not is_nil(Map.get(obj, :attached_to)), "on=##{obj.attached_to}")

    if parts == [], do: "", else: " [" <> Enum.join(parts, ", ") <> "]"
  end

  defp format_obj_counters(counters) do
    Enum.map_join(counters, ",", fn {k, v} -> "#{v}x#{k}" end)
  end

  defp maybe_add_flag(list, true, item), do: list ++ [item]
  defp maybe_add_flag(list, _, _item), do: list

  defp maybe_add_face_up_flag(list, true, %{face_down?: true, face_up: %{name: name} = fu})
       when is_binary(name) do
    pt =
      if Map.get(fu, :power) && Map.get(fu, :toughness),
        do: " #{fu.power}/#{fu.toughness}",
        else: ""

    list ++ ["face-up: #{name}#{pt}"]
  end

  defp maybe_add_face_up_flag(list, _on_bf?, _obj), do: list

  defp format_graveyards(proj) do
    lines = Enum.flat_map(proj.turn_order, &format_player_graveyard(proj, &1))
    if lines == [], do: "", else: "GRAVEYARDS:\n" <> Enum.join(lines, "\n")
  end

  defp format_player_graveyard(proj, pid) do
    case Map.fetch!(proj.players, pid).graveyard do
      [] ->
        []

      gy ->
        names = gy |> Enum.take(@max_graveyard_names) |> Enum.map_join(", ", &(&1.name || "card"))
        extra = overflow_suffix(length(gy), @max_graveyard_names)

        inst_sorc =
          Enum.count(gy, fn obj ->
            types = Map.get(obj, :types, [])
            :instant in types or :sorcery in types
          end)

        count_note = if inst_sorc > 0, do: " (#{inst_sorc} inst/sorc)", else: ""
        ["  #{pid}#{count_note}: #{names}#{extra}"]
    end
  end

  defp format_exile([], _player_order), do: ""

  defp format_exile(exile, player_order) do
    grouped = Enum.group_by(exile, &(Map.get(&1, :owner_id) || Map.get(&1, :controller_id)))
    lines = Enum.flat_map(player_order, &format_player_exile(Map.get(grouped, &1, []), &1))
    if lines == [], do: "", else: "EXILE:\n" <> Enum.join(lines, "\n")
  end

  defp format_player_exile([], _pid), do: []

  defp format_player_exile(objs, pid) do
    {hidden, visible} =
      Enum.split_with(objs, &(Map.get(&1, :face_down?, false) or Map.get(&1, :hidden?, false)))

    vis_names =
      visible |> Enum.take(@max_exile_cards) |> Enum.map_join(", ", &(&1.name || "card"))

    vis_part = vis_names <> overflow_suffix(length(visible), @max_exile_cards)
    hidden_str = if hidden != [], do: "#{length(hidden)} face-down", else: ""

    summary = [vis_part, hidden_str] |> Enum.reject(&(&1 == "")) |> Enum.join(", ")
    ["  #{pid}: #{summary}"]
  end

  defp overflow_suffix(total, limit) when total > limit, do: " (+#{total - limit} more)"
  defp overflow_suffix(_, _), do: ""

  # --- Legal Notepad & Turn-Grouped Play History ---

  defp format_known_opp_hand([]), do: ""

  defp format_known_opp_hand(known) do
    formatted =
      known
      |> Enum.frequencies()
      |> Enum.sort()
      |> Enum.map_join(", ", fn {name, n} -> if(n > 1, do: "#{n}x #{name}", else: name) end)

    "KNOWN OPPONENT CARDS IN HAND (legally revealed/bounced): #{formatted}"
  end

  defp format_recent_plays([], _ctx), do: ""

  defp format_recent_plays(events, ctx) do
    {entries, _turn} = Enum.reduce(events, {[], nil}, &collect_play_entry/2)
    min_plays = Map.get(ctx, :min_recent_plays, 0)
    limit = max(@max_recent_plays, min(min_plays, @max_retained_recent_events))
    recent = entries |> Enum.reverse() |> Enum.take(-limit)

    if recent == [] do
      ""
    else
      omitted = max(min_plays - length(recent), 0)
      omitted_lines = if omitted > 0, do: ["(+#{omitted} more earlier)"], else: []

      lines =
        omitted_lines ++ (recent |> Enum.chunk_by(&elem(&1, 0)) |> Enum.map(&format_turn_chunk/1))

      "RECENT PLAYS:\n" <> Enum.map_join(lines, "\n", &("  " <> &1))
    end
  end

  defp collect_play_entry(%{type: :turn_started, turn_number: t}, {acc, _cur}), do: {acc, t}

  defp collect_play_entry(%{type: type} = ev, {acc, cur_turn}) do
    if MapSet.member?(@meaningful_events, type) do
      append_summarized_play(summarize_play(ev), cur_turn, acc)
    else
      {acc, cur_turn}
    end
  end

  defp collect_play_entry(_ev, state), do: state

  defp append_summarized_play(nil, cur_turn, acc), do: {acc, cur_turn}
  defp append_summarized_play(text, cur_turn, acc), do: {[{cur_turn, text} | acc], cur_turn}

  defp format_turn_chunk(chunk) do
    turn = chunk |> hd() |> elem(0)
    prefix = if is_integer(turn), do: "T#{turn}: ", else: ""
    prefix <> Enum.map_join(chunk, "; ", &elem(&1, 1))
  end

  defp summarize_play(%{type: :play_land, player_id: pid} = ev) do
    "#{pid} played #{event_card_name(ev) || "land"}"
  end

  defp summarize_play(%{type: :cast_spell, player_id: pid} = ev) do
    "#{pid} cast #{event_card_name(ev) || "spell"}"
  end

  defp summarize_play(%{type: :activate_ability, player_id: pid} = ev) do
    "#{pid} activated #{event_card_name(ev) || "ability"}"
  end

  defp summarize_play(%{type: :counter_stack_object} = ev) do
    "#{event_card_name(ev) || "spell"} countered"
  end

  defp summarize_play(%{type: :card_cycled, player_id: pid} = ev) do
    "#{pid} cycled #{event_card_name(ev) || "card"}"
  end

  defp summarize_play(%{type: :declare_attackers, player_id: pid, attackers: atks})
       when is_list(atks) and atks != [] do
    "#{pid} attacked (#{length(atks)})"
  end

  defp summarize_play(%{type: :declare_blockers, player_id: pid, distinct_blockers: n})
       when is_integer(n) and n > 0 do
    "#{pid} blocked (#{n})"
  end

  defp summarize_play(%{type: :declare_blockers, player_id: pid, blockers: blks})
       when is_list(blks) and blks != [] do
    "#{pid} blocked (#{count_distinct_blockers(blks)})"
  end

  defp summarize_play(%{type: :deal_damage, amount: amt} = ev)
       when is_integer(amt) and amt > 0 do
    src = event_card_name(ev) || "damage"
    tgt = format_damage_target(ev.target)
    "#{src} dealt #{amt}#{tgt}"
  end

  # Damage has its own event, including the source and target.
  defp summarize_play(%{type: :life_change, reason: :damage}), do: nil

  defp summarize_play(%{type: :life_change, player_id: pid, delta: delta, new_life: life})
       when delta != 0 do
    verb = if delta > 0, do: "gained", else: "lost"
    "#{pid} #{verb} #{abs(delta)} life (now #{life})"
  end

  defp summarize_play(%{type: :move_zone, from: from, to: to} = ev) do
    summarize_zone_move(from, to, event_card_name(ev))
  end

  defp summarize_play(_), do: nil

  defp count_distinct_blockers(blks) do
    blks
    |> Enum.with_index()
    |> Enum.uniq_by(fn {entry, idx} ->
      case Map.get(entry, :blocker) do
        %{object_id: oid} when is_integer(oid) ->
          {:id, oid}

        oid when is_integer(oid) ->
          {:id, oid}

        _ ->
          case Map.get(entry, :blocker_id) do
            oid when is_integer(oid) -> {:id, oid}
            _ -> {:anon, idx}
          end
      end
    end)
    |> length()
  end

  defp summarize_zone_move(:battlefield, {:graveyard, pid}, name) when is_binary(name),
    do: "#{pid}'s #{name} died"

  defp summarize_zone_move(:battlefield, {:hand, pid}, name) when is_binary(name),
    do: "#{pid}'s #{name} bounced to hand"

  defp summarize_zone_move(:battlefield, :exile, name) when is_binary(name),
    do: "#{name} exiled"

  defp summarize_zone_move({:hand, pid}, {:graveyard, pid}, name) when is_binary(name),
    do: "#{pid} discarded #{name}"

  defp summarize_zone_move(_, _, _), do: nil

  defp format_damage_target(%{kind: :player, player_id: pid}), do: " to #{pid}"
  defp format_damage_target(%{kind: :object, name: name}) when is_binary(name), do: " to #{name}"
  defp format_damage_target({:player, pid}), do: " to #{pid}"
  defp format_damage_target(pid) when is_binary(pid) or is_atom(pid), do: " to #{pid}"
  defp format_damage_target(_), do: ""

  defp event_card_name(ev) do
    case Map.get(ev, :card) do
      %{name: n} when is_binary(n) and n != "" ->
        n

      _ ->
        case Map.get(ev, :source) do
          %{name: n} when is_binary(n) and n != "" -> n
          _ -> Map.get(ev, :name) || Map.get(ev, :source_name)
        end
    end
  end

  defp compact_abilities(obj, on_bf? \\ false) do
    raw_texts =
      obj
      |> Map.get(:abilities, [])
      |> Enum.map(& &1.text)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    has_linked_ltb? =
      Enum.any?(raw_texts, fn t ->
        down = String.downcase(t)
        String.contains?(down, "leaves the battlefield") or String.contains?(down, "exiled card")
      end)

    filtered =
      if on_bf? and not has_linked_ltb? do
        Enum.reject(raw_texts, &spent_etb_ability?/1)
      else
        raw_texts
      end

    text = Enum.join(filtered, " / ")

    if String.length(text) > @max_ability_text_len,
      do: String.slice(text, 0, @max_ability_text_len - 1) <> "…",
      else: text
  end

  defp spent_etb_ability?(text) do
    down = text |> String.trim() |> String.downcase()

    down == "cascade" or
      (String.starts_with?(down, "when ") and String.contains?(down, " enters") and
         not String.contains?(down, "until ") and not String.contains?(down, "as long as")) or
      (String.contains?(down, "enters tapped") and not String.contains?(down, ":"))
  end
end
