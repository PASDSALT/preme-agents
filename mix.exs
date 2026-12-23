defmodule PremeAgents.MixProject do
  use Mix.Project

  def project do
    [
      app: :preme_agents,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [
        preme_dependency(),
        {:yaml_elixir, "~> 2.12"}
      ]
    ]
  end

  defp preme_dependency do
    case System.get_env("PREME_PATH") do
      path when is_binary(path) and path != "" ->
        {:preme, path: Path.expand(path), override: true}

      _ ->
        {:preme,
         git: "https://github.com/PASDSALT/preme.git",
         ref: "2a308c8467c4affc30fd6fb053c58915cf3e6d30"}
    end
  end

  def application do
    [
      mod: {PremeAgents.Application, []},
      extra_applications: [:logger, :inets, :ssl, :public_key, :crypto]
    ]
  end
end
