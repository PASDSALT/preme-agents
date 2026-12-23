defmodule PremeAgents.CompiledProvenanceTest do
  use ExUnit.Case, async: false
  alias PremeAgents.{CompiledProvenance, Demo, Provenance}

  test "stale engine and edited transitive dependency are refused" do
    for mod <- [Preme, YamlElixir] do
      expected = %{mod => mod.module_info(:md5)}
      assert :ok = CompiledProvenance.compare!(expected, expected)

      assert_raise RuntimeError, ~r/recording refused/, fn ->
        CompiledProvenance.compare!(expected, %{mod => <<0>>})
      end
    end
  end

  @tag :tmp_dir
  test "a commit between recording boundaries discards the game", %{tmp_dir: dir} do
    {a, b, setup} = Demo.setup()

    git = fn args ->
      {_, 0} =
        System.cmd(
          "git",
          ["-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.org" | args],
          stderr_to_stdout: true
        )
    end

    git.(["init"])
    commit = fn -> git.(["commit", "--allow-empty", "-m", "fixture"]) end
    commit.()
    File.write!(Path.join(dir, "changed"), "edit")
    assert {_, true} = Provenance.git_state(dir)
    old = System.get_env("GIT_DIR")
    work = System.get_env("GIT_WORK_TREE")

    try do
      System.put_env("GIT_DIR", Path.join(dir, ".git"))
      System.put_env("GIT_WORK_TREE", dir)

      assert_raise RuntimeError, ~r/revision changed/, fn ->
        PremeAgents.record(
          a,
          b,
          [
            max_turns: 1,
            seed: 7,
            on_attempt: fn _ ->
              unless Process.get(:committed),
                do:
                  (
                    commit.()
                    Process.put(:committed, true)
                  )
            end
          ] ++ setup
        )
      end
    after
      for {key, value} <- [{"GIT_DIR", old}, {"GIT_WORK_TREE", work}] do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end
  end

  test "the recorder refuses a stale engine or dependency before the first attempt" do
    {a, b, setup} = Demo.setup()
    key = {CompiledProvenance, Provenance.current()}
    previous = :persistent_term.get(key, nil)
    Application.delete_env(:preme_agents, :recording_fixtures)

    try do
      for mod <- [Preme, YamlElixir] do
        # Replace the cached clean reference with a different executable identity.
        :persistent_term.put(key, %{mod => <<0>>})

        assert_raise RuntimeError, ~r/stale or changed modules/, fn ->
          PremeAgents.record(
            a,
            b,
            [on_attempt: fn _ -> flunk("game already started") end] ++ setup
          )
        end
      end
    after
      if previous, do: :persistent_term.put(key, previous), else: :persistent_term.erase(key)
      Application.put_env(:preme_agents, :recording_fixtures, true)
    end
  end
end
