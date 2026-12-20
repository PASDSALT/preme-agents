defmodule PremeAgents.MixProject do
  use Mix.Project

  def project do
    [
      app: :preme_agents,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [
        {:preme,
         git: "https://github.com/PASDSALT/preme.git",
         ref: "6545078f72023d371acb2dc9779df73dedef97ba"},
        {:yaml_elixir, "~> 2.12"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :inets, :ssl, :public_key, :crypto]]
end
