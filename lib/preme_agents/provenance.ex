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

  @doc false
  def sources(roots) do
    for root <- roots, root, path <- Path.wildcard(Path.join(root, "lib/**/*.ex")) do
      {path, :crypto.hash(:sha256, File.read!(path))}
    end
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
  @moduledoc false
  alias PremeAgents.Provenance

  @stamp Provenance.current()
  @roots for {mod, env} <- [{Preme, "PREME_PATH"}, {PremeAgents, "PREME_AGENTS_PATH"}],
             do: Provenance.checkout_dir(mod, env)
  @sources Provenance.sources(@roots)
  def __mix_recompile__?,
    do: @stamp != Provenance.current() or @sources != Provenance.sources(@roots)

  def verify! do
    if __mix_recompile__?(),
      do: raise("recording refused: source or revision changed since compilation")

    @stamp
  end
end
