defmodule PremeAgents.Provenance do
  @moduledoc """
  Captures the exact git revisions and working-tree cleanliness of the loaded
  `preme` and `preme-agents` checkouts so recordings, reproducer bundles, and
  verification receipts record what code produced them.
  """

  @type stamp :: %{
          preme_rev: String.t() | nil,
          preme_dirty?: boolean() | nil,
          preme_agents_rev: String.t() | nil,
          preme_agents_dirty?: boolean() | nil
        }

  @spec current() :: stamp()
  def current do
    {preme_rev, preme_dirty?} = checkout_state(Preme, "PREME_PATH")
    {agents_rev, agents_dirty?} = checkout_state(PremeAgents, "PREME_AGENTS_PATH")

    %{
      preme_rev: preme_rev,
      preme_dirty?: preme_dirty?,
      preme_agents_rev: agents_rev,
      preme_agents_dirty?: agents_dirty?
    }
  end

  @spec checkout_dir(module(), String.t()) :: String.t() | nil
  def checkout_dir(mod, env_var) do
    from_source(mod) || from_env(env_var)
  end

  @spec git_state(String.t() | nil) :: {String.t() | nil, boolean() | nil}
  def git_state(nil), do: {nil, nil}

  def git_state(dir) when is_binary(dir) do
    with {rev_out, 0} <-
           System.cmd("git", ["-C", dir, "rev-parse", "HEAD"], stderr_to_stdout: true),
         {status_out, 0} <-
           System.cmd("git", ["-C", dir, "status", "--porcelain"], stderr_to_stdout: true) do
      rev = String.trim(rev_out)
      dirty? = String.trim(status_out) != ""
      if rev != "", do: {rev, dirty?}, else: {nil, nil}
    else
      _ -> {nil, nil}
    end
  rescue
    ErlangError -> {nil, nil}
  end

  defp checkout_state(mod, env_var) do
    mod |> checkout_dir(env_var) |> git_state()
  end

  defp from_source(mod) do
    with true <- Code.ensure_loaded?(mod),
         compile when is_list(compile) <- mod.module_info(:compile),
         source when is_list(source) <- Keyword.get(compile, :source) do
      source
      |> List.to_string()
      |> Path.dirname()
      |> find_git_root()
    else
      _ -> nil
    end
  end

  defp from_env(env_var) do
    case System.get_env(env_var) do
      path when is_binary(path) and path != "" ->
        path |> Path.expand() |> find_git_root()

      _ ->
        nil
    end
  end

  defp find_git_root(dir) do
    expanded = Path.expand(dir)

    if File.exists?(Path.join(expanded, ".git")) do
      expanded
    else
      parent = Path.dirname(expanded)
      if parent == expanded, do: nil, else: find_git_root(parent)
    end
  end
end

defmodule PremeAgents.CompiledProvenance do
  @moduledoc """
  Compare executable BEAM identities with an isolated build of both Git trees.
  Only the reference build is cached. Each game checks both boundaries.
  """
  alias PremeAgents.Provenance
  @apps [:preme, :preme_agents, :yaml_elixir, :yamerl]

  def verify!(start \\ nil) do
    stamp = Provenance.current()

    fixture? =
      Code.ensure_loaded?(Mix) and Mix.env() == :test and
        Application.get_env(:preme_agents, :recording_fixtures, false)

    if !fixture? and (stamp.preme_dirty? != false or stamp.preme_agents_dirty? != false),
      do: raise("recording refused: dirty or missing checkout")

    result = Map.put(stamp, :build_check, if(fixture?, do: :fixture, else: :verified))
    if start && start != result, do: raise("recording refused: revision changed during game")

    unless fixture? do
      reference = reference!(stamp)
      compare!(reference, loaded(reference))
    end

    result
  end

  def compare!(expected, actual) do
    if expected == %{} or expected != actual do
      changed =
        for m <- Enum.uniq(Map.keys(expected) ++ Map.keys(actual)),
            expected[m] != actual[m],
            do: m

      raise "recording refused: stale or changed modules #{inspect(changed, limit: 6)}"
    end

    :ok
  end

  defp loaded(reference) do
    for mod <- Map.keys(reference), into: %{} do
      Code.ensure_loaded!(mod)
      {mod, mod.module_info(:md5)}
    end
  end

  defp reference!(stamp) do
    key = {__MODULE__, stamp}

    :persistent_term.get(key, nil) ||
      :global.trans({key, self()}, fn ->
        :persistent_term.get(key, nil) || build!(key, stamp)
      end)
  end

  defp build!(key, stamp) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "recording-" <> Base.url_encode64(:crypto.strong_rand_bytes(16))
      )

    File.mkdir!(dir)

    try do
      engine = archive!(dir, Preme, "PREME_PATH", stamp.preme_rev)
      agents = archive!(dir, PremeAgents, "PREME_AGENTS_PATH", stamp.preme_agents_rev)

      env = [
        {"PREME_PATH", engine},
        {"PREME_AGENTS_PATH", agents},
        {"MIX_ENV", "prod"},
        {"MIX_BUILD_PATH", nil},
        {"MIX_BUILD_ROOT", nil},
        {"MIX_DEPS_PATH", nil},
        {"HEX_OFFLINE", "1"}
      ]

      for args <- [["deps.get", "--check-locked"], ["compile"]] do
        case System.cmd("mix", args, cd: agents, env: env, stderr_to_stdout: true) do
          {_, 0} -> :ok
          {msg, _} -> raise "recording refused: clean build failed #{msg}"
        end
      end

      reference =
        for app <- @apps, path <- beams!(agents, app), into: %{} do
          {:ok, {m, hash}} = :beam_lib.md5(String.to_charlist(path))
          {m, hash}
        end

      :persistent_term.put(key, reference)
      reference
    after
      File.rm_rf!(dir)
    end
  end

  defp beams!(agents, app) do
    paths =
      Path.wildcard(Path.join([agents, "_build/prod/lib", Atom.to_string(app), "ebin/*.beam"]))

    if paths == [], do: raise("recording refused: missing #{app}")
    paths
  end

  @doc false
  def archive!(dir, mod, variable, rev) do
    path = Path.join(dir, variable)
    File.mkdir!(path)
    {tar, 0} = System.cmd("git", ["-C", Provenance.checkout_dir(mod, variable), "archive", rev])
    :ok = :erl_tar.extract({:binary, tar}, [{:cwd, String.to_charlist(path)}])
    path
  end
end
