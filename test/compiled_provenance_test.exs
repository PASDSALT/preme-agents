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

  @tag :tmp_dir
  test "the reference archives the requested revision even when HEAD moves", %{tmp_dir: dir} do
    git = fn args ->
      {out, 0} =
        System.cmd(
          "git",
          ["-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.org" | args],
          stderr_to_stdout: true
        )

      String.trim(out)
    end

    git.(["init"])

    [first, _] =
      for value <- ["first", "second"] do
        File.write!(Path.join(dir, "version"), value)
        git.(["add", "version"])
        git.(["commit", "-m", value])
        git.(["rev-parse", "HEAD"])
      end

    old = System.get_env("GIT_DIR")

    try do
      System.put_env("GIT_DIR", Path.join(dir, ".git"))
      archive = CompiledProvenance.archive!(dir, PremeAgents, "PREME_AGENTS_PATH", first)
      assert File.read!(Path.join(archive, "version")) == "first"
    after
      if old, do: System.put_env("GIT_DIR", old), else: System.delete_env("GIT_DIR")
    end
  end

  @tag timeout: 240_000
  test "a real offline build rejects changed loaded engine and YAML code" do
    previous = Application.get_env(:preme_agents, :recording_fixtures)
    Application.delete_env(:preme_agents, :recording_fixtures)
    old = Code.compiler_options(ignore_module_conflict: true)

    try do
      stamp = CompiledProvenance.verify!()
      assert stamp.build_check == :verified

      for mod <- [Preme, YamlElixir] do
        {^mod, original, file} = :code.get_object_code(mod)

        try do
          Code.compile_string(
            "defmodule #{inspect(mod)} do
 def changed?, do: true
end",
            List.to_string(mod.module_info(:compile)[:source])
          )

          assert mod.changed?()

          error =
            assert_raise RuntimeError, ~r/stale or changed modules/, fn ->
              CompiledProvenance.verify!()
            end

          assert error.message =~ inspect(mod)
        after
          :code.purge(mod)
          {:module, ^mod} = :code.load_binary(mod, file, original)
        end

        assert ^stamp = CompiledProvenance.verify!()
      end
    after
      Code.compiler_options(old)
      Application.put_env(:preme_agents, :recording_fixtures, previous)
    end
  end
end
