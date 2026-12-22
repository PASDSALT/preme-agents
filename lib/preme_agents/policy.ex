defmodule PremeAgents.Policy do
  @moduledoc """
  Adapter for `Preme.Playtest.Runner`. Pass `{PremeAgents.Policy, ctx}` per
  player via `:policies`. The optional `:on_trace` function receives only
  decision traces. Never log the context itself, which can contain credentials.
  """
  @behaviour Preme.Playtest.Policy
  alias PremeAgents.{DecisionClient, ModelContext}

  def new_ctx(opts \\ []) do
    opts |> DecisionClient.new_ctx() |> Map.put(:on_trace, opts[:on_trace])
  end

  @impl true
  def choose_action(view, actions, events, ctx) do
    resolved =
      ModelContext.annotate_declare_blockers_from_combat(
        events,
        Map.get(view, :combat),
        Map.get(view, :turn_number)
      )

    DecisionClient.choose_action(view, actions, resolved, ctx) |> unpack()
  end

  @impl true
  def answer_prompt(view, prompt, events, ctx) do
    resolved =
      ModelContext.annotate_declare_blockers_from_combat(
        events,
        Map.get(view, :combat),
        Map.get(view, :turn_number)
      )

    DecisionClient.answer_prompt(view, prompt, resolved, ctx) |> unpack()
  end

  defp unpack({answer, trace, ctx}) do
    if trace && ctx[:on_trace], do: ctx.on_trace.(trace)
    {answer, ctx}
  end
end
