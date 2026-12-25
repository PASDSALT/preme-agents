defmodule PremeAgents.Replay do
  @moduledoc """
  Self-contained recorded match replay data model, persistence (`.json.gz`),
  summary extraction, and instant random-access state reconstruction for
  scrubbing and beat-by-beat playback.
  """

  alias PremeAgents.Replay.Codec

  @schema_version 1

  @type beat :: %{
          index: pos_integer(),
          seq: pos_integer(),
          turn: non_neg_integer(),
          phase: atom() | nil,
          step: atom() | nil,
          delay_ms: non_neg_integer(),
          projection: map(),
          frames: [map()],
          event_log: [map()],
          decision: map() | nil
        }

  @type t :: %{
          schema_version: pos_integer(),
          id: String.t(),
          matchup_id: String.t() | nil,
          category: :classic | :preset | :custom,
          title: String.t(),
          era: String.t() | nil,
          event: String.t() | nil,
          story: String.t() | nil,
          adaptations: [String.t()],
          recorded_at: String.t(),
          mode: :live | :mixed | :demo,
          seed: non_neg_integer(),
          seats: map(),
          result: map(),
          initial_projection: map(),
          beats: [beat()]
        }

  @type summary :: %{
          id: String.t(),
          matchup_id: String.t() | nil,
          category: :classic | :preset | :custom,
          title: String.t(),
          era: String.t() | nil,
          event: String.t() | nil,
          story: String.t() | nil,
          adaptations: [String.t()],
          recorded_at: String.t(),
          mode: :live | :mixed | :demo,
          seats: map(),
          result: map(),
          beat_count: non_neg_integer(),
          turn_count: non_neg_integer(),
          decision_count: non_neg_integer(),
          file_size_bytes: non_neg_integer()
        }

  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc """
  Returns the effective recorded decision options for `seat_id`, merging
  `PremeAgents.DecisionClient.recorded_option_defaults/0` underneath stored
  values so historical replays that predate keys like `:anti_vote_split?`
  resolve to their historical defaults without mutating decoded replay maps.
  """
  @spec seat_decision_options(t(), String.t()) :: map()
  def seat_decision_options(replay, seat_id) when is_map(replay) and is_binary(seat_id) do
    stored =
      case Map.get(replay, :decision_options) do
        %{^seat_id => opts} when is_map(opts) -> opts
        _ -> %{}
      end

    Map.merge(PremeAgents.DecisionClient.recorded_option_defaults(), stored)
  end

  @doc """
  Marks decisions reversed by a later cancellation with the cancelling attempt index.
  Use the v4 attempts from this same game. Automatic steps can undo earlier beats
  even when the cancellation itself has no decision reference.
  """
  def mark_rollbacks(replay, attempts) do
    reversed =
      for %{outcome: {:cancelled, rollback}, attempt_index: index} <- attempts,
          id <- [index | rollback.rolled_back_attempts],
          into: %{},
          do: {id, index}

    by_decision =
      for %{attempt_index: id, decision_ref: ref} <- attempts,
          ref != nil,
          index = reversed[id],
          into: %{},
          do: {ref, index}

    update_in(replay.beats, fn beats ->
      Enum.map(beats, fn
        %{decision: %{id: ref} = decision} = beat when is_map_key(by_decision, ref) ->
          %{beat | decision: Map.put(decision, :rolled_back_by, by_decision[ref])}

        beat ->
          beat
      end)
    end)
  end

  @spec save!(t(), Path.t()) :: {:ok, non_neg_integer()}
  def save!(replay, path) when is_map(replay) and is_binary(path) do
    path |> Path.dirname() |> File.mkdir_p!()
    bytes = Codec.encode_gzip!(Map.put(replay, :schema_version, @schema_version))
    File.write!(path, bytes)
    {:ok, byte_size(bytes)}
  end

  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) when is_binary(path) do
    with {:ok, raw} <- File.read(path), do: decode(raw)
  end

  @doc "Decode and validate a replay from the same bytes used for a verification check."
  def decode(raw) when is_binary(raw) do
    with {:ok, decoded} <- Codec.decode_gzip(raw),
         :ok <- validate_replay(decoded) do
      {:ok, Map.put(decoded, :file_size_bytes, byte_size(raw))}
    end
  end

  @spec summary(t()) :: summary()
  def summary(replay) when is_map(replay) do
    beats = Map.get(replay, :beats, [])
    result = Map.get(replay, :result, %{})

    %{
      id: replay.id,
      matchup_id: Map.get(replay, :matchup_id),
      category: Map.get(replay, :category, :classic),
      title: replay.title,
      era: Map.get(replay, :era),
      event: Map.get(replay, :event),
      story: Map.get(replay, :story),
      adaptations: Map.get(replay, :adaptations, []),
      recorded_at: Map.get(replay, :recorded_at, ""),
      mode: Map.get(replay, :mode, :demo),
      seats: replay.seats,
      result: result,
      beat_count: length(beats),
      turn_count: Map.get(result, :turn_count, max_turn(beats)),
      decision_count: Enum.count(beats, &(Map.get(&1, :decision) != nil)),
      commentary_count: length(Map.get(replay, :commentary, [])),
      file_size_bytes: Map.get(replay, :file_size_bytes, 0)
    }
  end

  @doc """
  Computes the complete board state, accumulated event log, and accumulated
  Model Brain decisions (newest first) at `beat_index` (`0` = initial pregame
  state before beat 1).
  """
  @spec state_at_beat(t(), non_neg_integer()) :: %{
          beat_index: non_neg_integer(),
          seq: pos_integer(),
          turn: non_neg_integer(),
          projection: map(),
          event_log: [map()],
          decisions: [map()],
          finished?: boolean()
        }
  def state_at_beat(replay, raw_index) when is_map(replay) and is_integer(raw_index) do
    beats = Map.get(replay, :beats, [])
    total = length(beats)
    idx = raw_index |> max(0) |> min(total)

    if idx == 0 do
      proj = replay.initial_projection

      %{
        beat_index: 0,
        seq: 1,
        turn: Map.get(proj, :turn_number, 0),
        projection: proj,
        event_log: [],
        decisions: [],
        finished?: total == 0
      }
    else
      slice = Enum.take(beats, idx)
      last = List.last(slice)

      event_log = Enum.flat_map(slice, &Map.get(&1, :event_log, []))
      decisions = collect_decisions_newest_first(slice)

      %{
        beat_index: idx,
        seq: last.seq,
        turn: last.turn,
        projection: last.projection,
        event_log: event_log,
        decisions: decisions,
        finished?: idx >= total
      }
    end
  end

  defp collect_decisions_newest_first(beats) do
    Enum.reduce(beats, [], fn beat, acc ->
      case Map.get(beat, :decision) do
        nil -> acc
        trace -> [trace | acc]
      end
    end)
  end

  @doc """
  Returns the first beat index where each turn number begins, for quick
  turn-jump buttons on the replay scrubber.
  """
  @spec turn_bookmarks(t()) :: [
          %{turn: pos_integer(), beat_index: pos_integer(), active_id: String.t() | nil}
        ]
  def turn_bookmarks(%{beats: beats}) when is_list(beats) do
    beats
    |> Enum.reduce({MapSet.new(), []}, fn beat, {seen, acc} ->
      turn = Map.get(beat, :turn, 0)

      if turn > 0 and not MapSet.member?(seen, turn) do
        entry = %{
          turn: turn,
          beat_index: beat.index,
          active_id: Map.get(beat.projection, :active_player_id)
        }

        {MapSet.put(seen, turn), [entry | acc]}
      else
        {seen, acc}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  def turn_bookmarks(_), do: []

  @doc """
  Fetches beat at 1-based `beat_index`.
  """
  @spec fetch_beat(t(), pos_integer()) :: {:ok, beat()} | :error
  def fetch_beat(%{beats: beats}, idx) when is_integer(idx) and idx >= 1 do
    case Enum.at(beats, idx - 1) do
      nil -> :error
      beat -> {:ok, beat}
    end
  end

  def fetch_beat(_, _), do: :error

  defp validate_replay(%{
         schema_version: @schema_version,
         id: id,
         beats: beats,
         initial_projection: proj
       })
       when is_binary(id) and is_list(beats) and is_map(proj) do
    :ok
  end

  defp validate_replay(other) do
    {:error, {:invalid_replay_schema, Map.get(other, :schema_version)}}
  end

  defp max_turn([]), do: 0
  defp max_turn(beats), do: beats |> Enum.map(&Map.get(&1, :turn, 0)) |> Enum.max()
end
