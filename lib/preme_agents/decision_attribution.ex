defmodule PremeAgents.DecisionAttribution do
  @moduledoc """
  Trusted-driver causal continuation tracking for `PremeAgents.Recorder`.

  Links automatic follow-up prompt and payment attempts (`:auto_prompt`,
  `:auto_pay`, `:auto_cancel`) back to the owning policy decision only when
  PREME's live `%Preme.Prompt{}` and `%Preme.Playtest.Session{}` frames prove
  that the prompt is an uninterrupted continuation of the same player's open
  announcement.

  Never infers ownership from the last decision alone: opponent input,
  autonomous prompts (triggers, combat, resolution, pregame, SBA), smart
  passes, new decisions, rollbacks, abandoned prompts, and stale references
  all fail closed to `nil`.
  """

  alias Preme.Playtest.Session
  alias Preme.Prompt
  alias Preme.Prompt.StackContext

  @type continuation :: %{
          decision_id: pos_integer(),
          player_id: term(),
          prompt_id: pos_integer(),
          action_id: term(),
          root_attempt: pos_integer()
        }

  @doc """
  Resolves the owning policy `decision_id` for `prompt` only when `cont`
  matches the live engine prompt (`prompt_id`, `player_id`, open announcement,
  same `StackContext.action_id/1`) and the top open `Session` frame
  (`root_attempt` and `action_id`). Otherwise returns `nil`.
  """
  @spec resolve(continuation() | nil, map(), Session.t(), term(), map()) :: pos_integer() | nil
  def resolve(
        %{
          decision_id: decision_id,
          player_id: pid,
          prompt_id: prompt_id,
          action_id: action_id,
          root_attempt: root_attempt
        },
        %{pending_prompt: %Prompt{id: prompt_id, player_id: pid} = engine_prompt},
        %Session{frames: [%{root: root_attempt, action_id: action_id} | _]},
        pid,
        %{id: prompt_id}
      )
      when is_integer(decision_id) and decision_id > 0 and is_integer(prompt_id) and
             is_integer(root_attempt) and not is_nil(action_id) and action_id != :none do
    if StackContext.announcement_open?(engine_prompt) and
         StackContext.action_id(engine_prompt) == action_id do
      decision_id
    else
      nil
    end
  end

  def resolve(_cont, _engine_state, _session, _pid, _prompt), do: nil

  @doc """
  Establishes a fresh proven continuation after a policy decision (or its
  fallback retry) commits attempt `attempt_index` for `pid`.

  Returns `nil` whenever `decision_id` is `nil`, the attempt was cancelled,
  the resulting engine state has no open announcement prompt for `pid`, or
  `session.frames` does not contain a matching top frame recording
  `attempt_index`.
  """
  @spec open(pos_integer() | nil, term(), map(), Session.t(), map()) :: continuation() | nil
  def open(
        decision_id,
        pid,
        %{pending_prompt: %Prompt{id: prompt_id, player_id: pid} = engine_prompt},
        %Session{frames: [%{root: root_attempt, action_id: action_id, ids: ids} | _]},
        %{attempt_index: attempt_index, outcome: :ok}
      )
      when is_integer(decision_id) and decision_id > 0 and is_integer(prompt_id) and
             is_integer(root_attempt) and not is_nil(action_id) and action_id != :none do
    if StackContext.announcement_open?(engine_prompt) and
         StackContext.action_id(engine_prompt) == action_id and
         attempt_index in ids do
      %{
        decision_id: decision_id,
        player_id: pid,
        prompt_id: prompt_id,
        action_id: action_id,
        root_attempt: root_attempt
      }
    else
      nil
    end
  end

  def open(_decision_id, _pid, _engine_state, _session, _record), do: nil

  @doc """
  Advances an existing proven continuation after an automatic continuation
  step commits attempt `attempt_index` for `pid`.

  Preserves `decision_id` only if the resulting prompt remains in the exact
  same player's open announcement (`action_id` and `root_attempt` unchanged)
  and `attempt_index` was recorded on that top frame. Otherwise returns `nil`.
  """
  @spec advance(continuation() | nil, pos_integer() | nil, term(), map(), Session.t(), map()) ::
          continuation() | nil
  def advance(
        %{
          decision_id: decision_id,
          player_id: pid,
          action_id: action_id,
          root_attempt: root_attempt
        } = cont,
        decision_id,
        pid,
        %{pending_prompt: %Prompt{id: next_prompt_id, player_id: pid} = engine_prompt},
        %Session{frames: [%{root: root_attempt, action_id: action_id, ids: ids} | _]},
        %{attempt_index: attempt_index, outcome: :ok}
      )
      when is_integer(decision_id) and decision_id > 0 and is_integer(next_prompt_id) and
             not is_nil(action_id) and action_id != :none do
    if StackContext.announcement_open?(engine_prompt) and
         StackContext.action_id(engine_prompt) == action_id and
         attempt_index in ids do
      %{cont | prompt_id: next_prompt_id}
    else
      nil
    end
  end

  def advance(_cont, _decision_id, _pid, _engine_state, _session, _record), do: nil
end
