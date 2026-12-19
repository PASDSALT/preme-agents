defmodule PremeAgents.HeadlessTest do
  use ExUnit.Case, async: true

  alias PremeAgents.{Decks, Demo, Matchup, Policy, Replay}

  @tag :tmp_dir
  test "headless and recorded games agree, with a lossless TV recording", %{tmp_dir: dir} do
    {a, b, setup} = Demo.setup()
    opts = [seed: 43] ++ setup
    assert :ok = Preme.Deck.validate(a.cards, opts[:pool])
    assert :ok = Preme.Deck.validate(b.cards, opts[:pool])
    assert {:ok, result} = PremeAgents.play(a, b, opts)
    assert result.ended_reason == "normal"
    assert result.decision_count > 0
    assert {:ok, replay} = PremeAgents.record(a, b, opts)
    assert replay.mode == :demo
    assert Map.delete(result, :duration_seconds) == Map.delete(replay.result, :duration_seconds)
    assert replay.result.beat_count == length(replay.beats)
    assert replay.result.decision_count == Enum.count(replay.beats, & &1.decision)
    assert Enum.all?(result.seat_stats, fn {_, stats} -> stats.api_calls == 0 end)
    path = Path.join(dir, "match.json.gz")
    assert {:ok, bytes} = Replay.save!(replay, path)
    assert {:ok, loaded} = Replay.load(path)
    assert loaded.file_size_bytes == bytes
    assert Map.delete(loaded, :file_size_bytes) == replay
  end

  test "policies can drive a game in PREME's own playtest runner" do
    {a, b, setup} = Demo.setup()

    decks = %{
      left: Decks.expand_for_engine(a, setup[:pool]),
      right: Decks.expand_for_engine(b, setup[:pool])
    }

    pid = self()
    ctx = Policy.new_ctx(on_trace: fn trace -> send(pid, {:trace, trace}) end)

    result =
      Preme.Playtest.Runner.play_game(%{store: setup[:card_store]}, decks,
        seed: 43,
        policy_mod: Policy,
        policy_ctx: ctx,
        smart_pass?: true
      )

    assert result.status == :finished
    assert result.policy_decisions > 0
    assert result.findings == []
    assert_received {:trace, %{backend: :heuristic}}
  end

  test "decks with the same ID and reversed provider seats remain distinct" do
    {a, b, _} = Demo.setup()
    b = %{b | id: a.id}

    spec =
      Matchup.build(a, b,
        seat1_backend: :gemini,
        seat2_backend: :jev,
        seat1_model: "model-a",
        seat2_model: "model-b"
      )

    assert spec.mode == :live
    assert %{deck: ^a, backend: :gemini, model: "model-a"} = spec.seat1
    assert %{deck: ^b, backend: :jev, model: "model-b"} = spec.seat2
  end

  @tag :tmp_dir
  test "load and validate a local deck file without including the sideboard", %{tmp_dir: dir} do
    {a, _, setup} = Demo.setup()
    path = Path.join(dir, "deck.txt")
    File.write!(path, Enum.map(a.cards, &"#{&1.count} #{&1.card}\n") ++ ["Sideboard\n1 Other\n"])
    assert {:ok, deck} = Decks.resolve_file(path, setup[:pool])
    assert deck.cards == a.cards
    File.write!(path, "1 Missing\n")
    assert {:error, _} = Decks.resolve_file(path, setup[:pool])
  end
end
