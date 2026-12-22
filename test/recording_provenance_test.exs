defmodule PremeAgents.RecordingProvenanceTest do
  use ExUnit.Case, async: true
  alias PremeAgents.{ActionDedup, Demo, Replay}

  test "an ability with no display text does not suppress a cast" do
    card = %{
      object_id: 7,
      controller_id: "seat1",
      owner_id: "seat1",
      types: [:creature],
      abilities: [%{kind: :keyword, text: nil}]
    }

    proj = %{
      players: %{"seat1" => %{hand: [card], graveyard: []}},
      viewer_id: "seat1",
      battlefield: [],
      stack: [],
      exile: [],
      command: []
    }

    cast = {:cast_spell, 7, %{using: :normal}}
    assert [^cast] = ActionDedup.prune_redundant_actions([cast], proj)
  end

  @tag :tmp_dir
  test "a valid override retains the original proposal after saving", %{tmp_dir: dir} do
    {a, b, setup} = Demo.setup()

    override = fn
      :prompt, _, %{kind: :choose_starting_player}, "seat1" -> "seat2"
      :prompt, _, %{kind: :choose_starting_player}, "seat2" -> "seat1"
      _, _, _, action -> action
    end

    {:ok, r, _} =
      PremeAgents.record_with_diagnostics(
        a,
        b,
        [seed: 43, max_turns: 2, decision_override: override] ++ setup
      )

    path = Path.join(dir, "scripted.json.gz")
    {:ok, _} = Replay.save!(r, path)
    {:ok, loaded} = Replay.load(path)
    assert loaded.result.scripted?
    d = hd(loaded.beats).decision
    assert {:respond, _, answer} = d.applied_action
    assert d.policy_proposal in ["seat1", "seat2"] and answer != d.policy_proposal
    refute d.substituted?
  end
end
