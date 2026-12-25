defmodule PremeAgents.Policy do
  @moduledoc """
  Adapter for `Preme.Playtest.Runner`. Pass `{PremeAgents.Policy, ctx}` per
  player via `:policies`. The optional `:on_trace` function receives only
  decision traces. Never log the context itself, which can contain credentials.

  Trusted drivers with access to `%Preme.GameState{}` can call
  `prepare_prompt/4` before `answer_prompt/4` to share `PaymentBounds`
  enrichment and forced-answer classification with `PremeAgents.Recorder`
  without exposing `%Preme.GameState{}` to `DecisionClient` or
  `PremeAgents.Decision.scorer/1`.
  """
  @behaviour Preme.Playtest.Policy
  alias Preme.GameState
  alias PremeAgents.{DecisionClient, PaymentBounds}

  def new_ctx(opts \\ []) do
    opts
    |> DecisionClient.new_ctx()
    |> Map.put(:on_trace, opts[:on_trace])
    |> Map.put(:smart_pass?, Keyword.get(opts, :smart_pass?, false))
    |> Map.put(:manland_exclude_oid, Keyword.get(opts, :manland_exclude_oid))
  end

  @doc """
  Trusted-side prompt preparation sharing `PaymentBounds.prepare_prompt/4`
  using this policy context's `:card_store`, `:optional_x_sources`,
  `:manland_exclude_oid`, and `:smart_pass?` settings.

  Returns a plain-data map (`%{prompt, disposition, forced_answer, reason}`)
  suitable for passing `prepared.prompt` to `answer_prompt/4`. Never exposes
  `%Preme.GameState{}` to model requests or numbered selectors.
  """
  @spec prepare_prompt(GameState.t(), term(), map(), map()) :: %{
          prompt: map(),
          disposition: :decide | :engine_forced | :strategic_shortcut,
          forced_answer: {:ok, term()} | :none,
          reason: atom() | nil
        }
  def prepare_prompt(%GameState{} = engine_state, pid, prompt, ctx)
      when is_map(prompt) and is_map(ctx) do
    opts =
      [
        card_store: Map.get(ctx, :card_store),
        optional_x_sources: Map.get(ctx, :optional_x_sources, :auto),
        smart_pass?: Map.get(ctx, :smart_pass?, false)
      ] ++
        if(is_integer(Map.get(ctx, :manland_exclude_oid)),
          do: [manland_exclude_oid: ctx.manland_exclude_oid],
          else: []
        )

    PaymentBounds.prepare_prompt(engine_state, pid, prompt, opts)
  end

  @impl true
  def choose_action(view, actions, events, ctx) do
    DecisionClient.choose_action(view, actions, events, ctx) |> unpack()
  end

  @impl true
  def answer_prompt(view, prompt, events, ctx) do
    DecisionClient.answer_prompt(view, prompt, events, ctx) |> unpack()
  end

  defp unpack({answer, trace, ctx}) do
    if trace && ctx[:on_trace], do: ctx.on_trace.(trace)
    {answer, ctx}
  end
end
