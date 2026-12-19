defmodule PremeAgents.CLITest do
  use ExUnit.Case
  alias Mix.Tasks.Preme.Play
  alias PremeAgents.Replay

  @tag :tmp_dir
  test "batch games use consecutive seeds, default to local players, and preserve existing files",
       %{tmp_dir: dir} do
    path = Path.join(dir, "match.json.gz")
    args = ["--seed", "9", "--games", "2", "--max-turns", "1", "--record", path]
    ExUnit.CaptureIO.capture_io(fn -> Play.run(args) end)

    for i <- 1..2 do
      assert {:ok, replay} = Replay.load(Path.join(dir, "match-g#{i}.json.gz"))
      assert replay.seed == 8 + i
      assert replay.mode == :demo
      assert replay.result.ended_reason == "turn limit (1)"
    end

    assert_raise Mix.Error, ~r/overwrite/, fn -> Play.run(args) end
  end

  test "invalid inputs stop before starting games" do
    assert_raise Mix.Error, ~r/positive/, fn -> Play.run(["--games", "0"]) end
    assert_raise Mix.Error, ~r/heuristic/, fn -> Play.run(["--p1", "invalid"]) end
    assert_raise Mix.Error, ~r/deck2/, fn -> Play.run(["--deck1", "missing.yaml"]) end
  end
end
