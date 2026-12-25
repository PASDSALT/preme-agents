defmodule PremeAgents.DecisionTest do
  use ExUnit.Case, async: true
  alias PremeAgents.Decision

  test "mixed batches keep key identity, even with duplicate labels" do
    questions = %{
      "a" => %{
        "type" => "choice",
        "criteria" => %{"o001" => "same", "o000" => "same"},
        "instructions" => "pick"
      },
      "b" => %{"type" => "noul", "instructions" => "keep?"},
      "c" => %{
        "type" => "score",
        "criteria" => ["low", "medium", "high"],
        "instructions" => "rank"
      }
    }

    scorer =
      Decision.scorer(fn menu ->
        send(self(), menu)
        2
      end)

    assert {:ok, answers} =
             scorer.(%{
               questions: questions,
               proj: %{viewer_id: :a},
               kind: :test,
               observation: "board",
               ctx: %{api_key: "secret"}
             })

    assert_receive %{key: "a", labels: ["same", "same"]} = menu
    refute Map.has_key?(menu, :ctx)
    assert_receive %{key: "b", labels: ["Yes", "No"]}
    assert_receive %{key: "c", labels: ["low", "medium", "high"]}

    assert answers["a"] == %{
             "choice" => "o001",
             "probabilities" => %{"o000" => 0.0, "o001" => 1.0}
           }

    assert answers["b"] == %{"noul" => 0.0}
    assert answers["c"] == %{"score" => 1}
    for {k, q} <- questions, do: assert(Decision.valid_answer?(q, answers[k]))
  end

  test "invalid indices cannot select from the end or leak a partial batch" do
    q = %{"type" => "noul", "instructions" => "keep?"}

    for bad <- [0, -1, 3, nil] do
      scorer = Decision.scorer(fn %{key: key} -> if key == "a", do: 1, else: bad end)

      assert {:error, {:invalid_selection, "b"}} =
               scorer.(%{
                 questions: %{"a" => q, "b" => q},
                 proj: %{},
                 kind: :test,
                 observation: ""
               })
    end
  end
end
