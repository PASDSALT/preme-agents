defmodule PremeAgents.ReplayRollbackTest do
  use ExUnit.Case, async: true
  alias PremeAgents.Replay

  test "automatic cancellation reverses only the referenced earlier decisions" do
    replay = %{
      beats: [
        %{decision: %{id: 1}},
        %{decision: nil},
        %{decision: %{id: 2}},
        %{decision: %{id: 3}}
      ]
    }

    attempts = [
      %{attempt_index: 1, decision_ref: 1, outcome: :ok},
      %{attempt_index: 2, decision_ref: nil, outcome: :ok},
      %{attempt_index: 3, decision_ref: 2, outcome: :ok},
      %{attempt_index: 4, decision_ref: 3, outcome: :ok},
      %{
        attempt_index: 5,
        decision_ref: nil,
        outcome: {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 4]}}
      }
    ]

    marked = Replay.mark_rollbacks(replay, attempts)

    assert Enum.map(marked.beats, & &1.decision) == [
             %{id: 1, rolled_back_by: 5},
             nil,
             %{id: 2},
             %{id: 3, rolled_back_by: 5}
           ]

    assert marked == Replay.mark_rollbacks(marked, attempts)
  end
end
