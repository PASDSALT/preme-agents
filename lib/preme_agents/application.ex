defmodule PremeAgents.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    PremeAgents.PremeCompat.check!()
    Supervisor.start_link([], strategy: :one_for_one, name: PremeAgents.Supervisor)
  end
end
