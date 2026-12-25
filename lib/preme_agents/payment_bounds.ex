defmodule PremeAgents.PaymentBounds do
  @moduledoc """
  Driver-boundary adapter for `:choose_x`, `:choose_squad`, and
  `:pay_optional_cost` prompts.

  Ownership split:
    * PREME owns integer reachability, examined windows, source policy
      semantics, sound upper-bound proofs, uniqueness, and proofs of
      impossibility via `Preme.LegalActions.choice_bounds/3` (for `:choose_x`
      and `:choose_squad`) and `Preme.PaymentPlanner.feasibility/3` /
      `max_payable_x/4` (for `:pay_optional_cost`).
    * `PremeAgents` owns search window and bounded expansion limits, menu
      construction, ranking/heuristic preference rules, and fallback recording.

  Returns strictly plain data (never `%Preme.GameState{}` or engine structs) so
  drivers can attach `:payment_bounds` to projected prompts before handing them
  to `PremeAgents.DecisionClient`.
  """

  alias Preme.{Engine, GameState, LegalActions, PaymentPlanner}
  alias Preme.Prompt.PaymentSpec

  @default_x_menu_limit 12
  @default_x_expand_limit 24
  @default_squad_menu_limit 8
  @default_squad_expand_limit 16

  @spec default_x_menu_limit() :: pos_integer()
  def default_x_menu_limit, do: @default_x_menu_limit

  @spec default_x_expand_limit() :: pos_integer()
  def default_x_expand_limit, do: @default_x_expand_limit

  @spec default_squad_menu_limit() :: pos_integer()
  def default_squad_menu_limit, do: @default_squad_menu_limit

  @spec default_squad_expand_limit() :: pos_integer()
  def default_squad_expand_limit, do: @default_squad_expand_limit

  @doc """
  Attaches `:payment_bounds` to supported payment/numeric choice prompts
  (`:choose_x`, `:choose_squad`, `:pay_optional_cost`), leaving other prompts
  unchanged.
  """
  @spec enrich_prompt(GameState.t(), term(), map(), keyword()) :: map()
  def enrich_prompt(engine_state, pid, prompt, opts \\ [])

  def enrich_prompt(%GameState{} = engine_state, pid, %{kind: :choose_x} = prompt, opts) do
    Map.put(prompt, :payment_bounds, choose_x_bounds(engine_state, pid, prompt, opts))
  end

  def enrich_prompt(%GameState{} = engine_state, pid, %{kind: :choose_squad} = prompt, opts) do
    Map.put(prompt, :payment_bounds, choose_squad_bounds(engine_state, pid, prompt, opts))
  end

  def enrich_prompt(
        %GameState{} = engine_state,
        pid,
        %{kind: :pay_optional_cost, options: %{has_x?: true}} = prompt,
        opts
      ) do
    Map.put(prompt, :payment_bounds, optional_x_bounds(engine_state, pid, prompt, opts))
  end

  def enrich_prompt(
        %GameState{} = engine_state,
        pid,
        %{kind: :pay_optional_cost} = prompt,
        opts
      ) do
    Map.put(prompt, :payment_bounds, optional_cost_bounds(engine_state, pid, prompt, opts))
  end

  def enrich_prompt(_engine_state, _pid, prompt, _opts), do: prompt

  @doc """
  Returns `true` only when `bounds` proves payment/choice is impossible under
  all applicable policies with zero uncertainty and zero unexamined values.
  """
  @spec definitely_unpayable?(map() | nil) :: boolean()
  def definitely_unpayable?(%{proven_impossible?: true}), do: true
  def definitely_unpayable?(%{definitely_unpayable?: true}), do: true
  def definitely_unpayable?(_), do: false

  @doc """
  Returns `{:ok, answer}` when `prompt`'s attached `:payment_bounds` carries an
  engine-proven forced answer (distinct from a policy choice or limited-search
  fallback):

    * `{:ok, unique_value}` when `:choose_x` or `:choose_squad` has
      `proven_unique?: true` and an integer `unique_value`.
    * `{:ok, :cancel}` when a cancellable `:choose_x` or `:choose_squad` prompt
      has `proven_impossible?: true`.
    * `{:ok, false}` when `:pay_optional_cost` is `definitely_unpayable?`.
    * `:none` otherwise.
  """
  @spec forced_answer(map()) :: {:ok, term()} | :none
  def forced_answer(%{
        kind: kind,
        payment_bounds: %{kind: kind, proven_unique?: true, unique_value: val}
      })
      when kind in [:choose_x, :choose_squad] and is_integer(val) do
    {:ok, val}
  end

  def forced_answer(%{
        kind: kind,
        cancellable?: true,
        payment_bounds: %{kind: kind, proven_impossible?: true}
      })
      when kind in [:choose_x, :choose_squad] do
    {:ok, :cancel}
  end

  def forced_answer(%{kind: :pay_optional_cost, payment_bounds: bounds}) do
    if definitely_unpayable?(bounds), do: {:ok, false}, else: :none
  end

  def forced_answer(_prompt), do: :none

  @doc """
  Queries `Preme.LegalActions.choice_bounds/3` for a pending `:choose_x` prompt
  across the bounded menu window (expanding once up to `expand_limit` over the
  full window when fewer than two candidates are found and unexamined values
  remain above the initial window).
  """
  @spec choose_x_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def choose_x_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    query_choice_bounds(
      :choose_x,
      engine_state,
      pid,
      prompt,
      @default_x_menu_limit,
      @default_x_expand_limit,
      opts
    )
  end

  @doc """
  Queries `Preme.LegalActions.choice_bounds/3` for a pending `:choose_squad`
  prompt across the bounded menu window (expanding once up to `expand_limit`
  over the full window when fewer than two candidates are found and unexamined
  values remain above the initial window).
  """
  @spec choose_squad_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def choose_squad_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    query_choice_bounds(
      :choose_squad,
      engine_state,
      pid,
      prompt,
      @default_squad_menu_limit,
      @default_squad_expand_limit,
      opts
    )
  end

  @doc """
  Computes three-valued `:auto` and `:all_sources` feasibility bounds for a
  pending `:pay_optional_cost` prompt with `has_x?: true` using
  `Preme.PaymentPlanner.feasibility/3` and `max_payable_x/4`.
  """
  @spec optional_x_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def optional_x_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    menu_limit = Keyword.get(opts, :menu_limit, @default_x_menu_limit)
    prompt_opts = Map.get(prompt, :options) || %{}
    prompt_max = Map.get(prompt_opts, :max)
    mana_cost = Map.get(prompt_opts, :mana_cost) || %{X: 1}

    window_hi =
      case prompt_max do
        m when is_integer(m) -> max(0, min(m, menu_limit))
        _ -> max(0, menu_limit)
      end

    values = if window_hi >= 1, do: Enum.to_list(1..window_hi), else: []

    auto =
      probe_optional_x_policy(engine_state, pid, values, mana_cost, prompt_max, window_hi, :auto)

    all =
      probe_optional_x_policy(
        engine_state,
        pid,
        values,
        mana_cost,
        prompt_max,
        window_hi,
        :all_sources
      )

    manual_only = all.reachable_values -- auto.reachable_values
    has_unknown? = auto.unknown_values != [] or all.unknown_values != []
    unexamined_above? = auto.unexamined_above? or all.unexamined_above?
    truncated? = auto.truncated? or all.truncated?

    definitely_unpayable? =
      auto.reachable_values == [] and auto.unknown_values == [] and
        all.reachable_values == [] and all.unknown_values == [] and
        not unexamined_above?

    %{
      kind: :pay_optional_x,
      min: 1,
      prompt_max: prompt_max,
      menu_limit: menu_limit,
      probed_max: window_hi,
      auto_verdicts: auto.verdicts,
      all_verdicts: all.verdicts,
      auto_reachable_values: auto.reachable_values,
      auto_unknown_values: auto.unknown_values,
      auto_unreachable_values: auto.unreachable_values,
      all_reachable_values: all.reachable_values,
      all_unknown_values: all.unknown_values,
      all_unreachable_values: all.unreachable_values,
      manual_only_values: manual_only,
      reachable_values: auto.reachable_values,
      unknown_values: auto.unknown_values,
      unreachable_values: auto.unreachable_values,
      unknown_reasons: Enum.uniq(auto.unknown_reasons ++ all.unknown_reasons) |> Enum.sort(),
      auto_max_proven: List.last(auto.reachable_values),
      all_max_proven: List.last(all.reachable_values),
      max_proven_value: List.last(auto.reachable_values),
      auto_payable?: auto.reachable_values != [],
      all_sources_payable?: all.reachable_values != [],
      manual_only?: auto.reachable_values == [] and manual_only != [],
      has_unknown?: has_unknown?,
      auto_has_unknown?: auto.unknown_values != [],
      all_has_unknown?: all.unknown_values != [],
      truncated?: truncated?,
      unexamined_above?: unexamined_above?,
      auto_exact_max?: auto.exact_max?,
      all_exact_max?: all.exact_max?,
      exact_max?: auto.exact_max? and all.exact_max? and not unexamined_above?,
      proven?: not has_unknown? and not unexamined_above?,
      definitely_unpayable?: definitely_unpayable?
    }
  end

  @doc """
  Computes three-valued `:auto` and `:all_sources` feasibility bounds for a
  fixed `:pay_optional_cost` prompt (handling both mana and non-mana optional
  costs such as paying life).
  """
  @spec optional_cost_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def optional_cost_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    engine_opts = engine_opts(opts)

    case PaymentSpec.from_state(engine_state, pid, []) do
      {:ok, _spec} ->
        auto_v = safe_feasibility(engine_state, pid, sources: :auto)
        all_v = safe_feasibility(engine_state, pid, sources: :all_sources)

        auto_payable? = auto_v == :ok
        all_payable? = all_v == :ok
        has_unknown? = match?({:unsure, _}, auto_v) or match?({:unsure, _}, all_v)

        reasons =
          [auto_v, all_v]
          |> Enum.flat_map(fn
            {:unsure, r} -> [r]
            _ -> []
          end)
          |> Enum.uniq()
          |> Enum.sort()

        %{
          kind: :pay_optional_cost,
          payment_type: :mana_or_spec,
          auto_verdict: auto_v,
          all_sources_verdict: all_v,
          auto_payable?: auto_payable?,
          all_sources_payable?: all_payable?,
          payable?: all_payable?,
          manual_only?: not auto_payable? and all_payable?,
          has_unknown?: has_unknown?,
          unknown_reasons: reasons,
          proven?: not has_unknown?,
          definitely_unpayable?: match?({:error, _}, auto_v) and match?({:error, _}, all_v)
        }

      {:error, :no_pending_payment} ->
        verdict = probe_non_mana_optional(engine_state, pid, prompt.id, engine_opts)
        has_unknown? = match?({:unknown, _}, verdict)

        reasons =
          case verdict do
            {:unknown, r} -> [r]
            _ -> []
          end

        %{
          kind: :pay_optional_cost,
          payment_type: :non_mana,
          verdict: verdict,
          auto_verdict: verdict,
          all_sources_verdict: verdict,
          auto_payable?: verdict == :reachable,
          all_sources_payable?: verdict == :reachable,
          payable?: verdict == :reachable,
          manual_only?: false,
          has_unknown?: has_unknown?,
          unknown_reasons: reasons,
          proven?: not has_unknown?,
          definitely_unpayable?: verdict == :unreachable
        }

      {:error, reason} ->
        %{
          kind: :pay_optional_cost,
          payment_type: :unknown,
          auto_verdict: {:unsure, reason},
          all_sources_verdict: {:unsure, reason},
          auto_payable?: false,
          all_sources_payable?: false,
          payable?: false,
          manual_only?: false,
          has_unknown?: true,
          unknown_reasons: [reason],
          proven?: false,
          definitely_unpayable?: false
        }
    end
  end

  # --- Engine choice_bounds/3 Adapter ---

  defp query_choice_bounds(
         kind,
         engine_state,
         pid,
         prompt,
         default_limit,
         default_expand,
         opts
       ) do
    prompt_opts = Map.get(prompt, :options) || %{}
    prompt_min_hint = normalize_min(Map.get(prompt_opts, :min))
    prompt_max_hint = Map.get(prompt_opts, :max)
    menu_limit = Keyword.get(opts, :menu_limit, default_limit)
    expand_limit = Keyword.get(opts, :expand_limit, max(menu_limit, default_expand))
    sources = Keyword.get(opts, :sources, :all_sources)
    budget = Keyword.get(opts, :budget)
    explicit_min = Keyword.get(opts, :min)

    base_opts =
      [sources: sources] ++
        if(is_integer(prompt[:id]), do: [prompt_id: prompt.id], else: []) ++
        if(not is_nil(budget), do: [budget: budget], else: []) ++
        engine_opts(opts)

    initial_opts =
      if is_nil(explicit_min) and menu_limit == default_limit do
        base_opts
      else
        win_min = explicit_min || prompt_min_hint

        base_opts ++
          if(not is_nil(explicit_min), do: [min: explicit_min], else: []) ++
          [max: win_min + menu_limit]
      end

    case safe_choice_bounds(engine_state, pid, initial_opts) do
      {:ok, b1} ->
        maybe_expand_choice_bounds(
          engine_state,
          pid,
          b1,
          base_opts,
          menu_limit,
          expand_limit,
          budget
        )

      {:error, reason} ->
        error_choice_bounds(
          kind,
          prompt[:id],
          sources,
          prompt_min_hint,
          prompt_max_hint,
          menu_limit,
          expand_limit,
          reason
        )
    end
  end

  defp maybe_expand_choice_bounds(
         engine_state,
         pid,
         b1,
         base_opts,
         menu_limit,
         expand_limit,
         budget
       ) do
    candidates = length(b1.reachable_values) + length(b1.unknown_values)

    expand_hi =
      (b1.window_min + expand_limit)
      |> clamp_cap(b1.prompt_max)
      |> clamp_cap(b1.upper_bound)

    examined_max = b1.examined_max || b1.window_min - 1

    budget_allows_expand? =
      not b1.budget_exhausted? and
        (is_nil(budget) or (is_integer(budget) and budget - b1.work_used > b1.work_used))

    if candidates < 2 and b1.unexamined_above? and budget_allows_expand? and
         expand_hi > examined_max do
      expand_opts =
        base_opts
        |> Keyword.delete(:budget)
        |> Kernel.++(
          if(b1.window_min > b1.prompt_min, do: [min: b1.window_min], else: []) ++
            [max: expand_hi] ++
            if(is_integer(budget), do: [budget: budget - b1.work_used], else: [])
        )

      case safe_choice_bounds(engine_state, pid, expand_opts) do
        {:ok, b2} ->
          decorate_choice_bounds(b2, menu_limit, expand_limit, true, b1.work_used + b2.work_used)

        {:error, _reason} ->
          decorate_choice_bounds(b1, menu_limit, expand_limit, false, b1.work_used)
      end
    else
      decorate_choice_bounds(b1, menu_limit, expand_limit, false, b1.work_used)
    end
  end

  defp decorate_choice_bounds(b, menu_limit, expand_limit, expanded?, total_work) do
    Map.merge(b, %{
      min: b.window_min,
      probed_max: b.examined_max,
      menu_limit: menu_limit,
      expand_limit: expand_limit,
      expanded?: expanded?,
      total_work_used: total_work,
      max_proven_value: b.highest_witnessed,
      has_unknown?: b.unknown_values != [],
      truncated?: b.unexamined_above? or b.unexamined_below? or b.budget_exhausted?,
      proven?: b.complete?,
      definitely_unpayable?: b.proven_impossible?,
      error: nil
    })
  end

  defp error_choice_bounds(
         kind,
         prompt_id,
         sources,
         prompt_min,
         prompt_max,
         menu_limit,
         expand_limit,
         reason
       ) do
    %{
      prompt_id: prompt_id,
      kind: kind,
      stage: :commit,
      sources: sources,
      prompt_min: prompt_min,
      prompt_max: prompt_max,
      window_min: prompt_min,
      window_max: nil,
      examined_min: nil,
      examined_max: nil,
      min: prompt_min,
      probed_max: nil,
      menu_limit: menu_limit,
      expand_limit: expand_limit,
      expanded?: false,
      verdicts: %{},
      reachable_values: [],
      unreachable_values: [],
      unknown_values: [],
      unknown_reasons: [reason],
      upper_bound: nil,
      upper_bound_proof: :unproven,
      highest_witnessed: nil,
      max_proven_value: nil,
      exact_max: nil,
      exact_max?: false,
      proven_unique?: false,
      unique_value: nil,
      proven_impossible?: false,
      definitely_unpayable?: false,
      unexamined_below?: false,
      unexamined_above?: true,
      complete?: false,
      proven?: false,
      has_unknown?: true,
      truncated?: false,
      budget_exhausted?: false,
      work_used: 0,
      total_work_used: 0,
      error: reason
    }
  end

  defp safe_choice_bounds(engine_state, pid, opts) do
    LegalActions.choice_bounds(engine_state, pid, opts)
  rescue
    e -> {:error, {:probe_exception, Exception.message(e)}}
  end

  defp clamp_cap(val, cap) when is_integer(cap), do: min(val, cap)
  defp clamp_cap(val, _cap), do: val

  defp normalize_min(n) when is_integer(n) and n >= 0, do: n
  defp normalize_min(_), do: 0

  # --- Optional Payment Helpers (P9 PaymentPlanner; P13 owns optional execution) ---

  defp probe_optional_x_policy(
         engine_state,
         pid,
         values,
         mana_cost,
         prompt_max,
         window_hi,
         policy
       ) do
    probed =
      for x <- values do
        {x, safe_feasibility(engine_state, pid, x_value: x, sources: policy)}
      end

    verdicts = Map.new(probed)
    reachable = for {x, :ok} <- probed, do: x
    unknown = for {x, {:unsure, _}} <- probed, do: x
    unreachable = for {x, {:error, _}} <- probed, do: x

    unknown_reasons =
      probed
      |> Enum.flat_map(fn
        {_x, {:unsure, r}} -> [r]
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.sort()

    max_opts =
      [sources: policy] ++ if(is_integer(prompt_max), do: [max: prompt_max], else: [])

    {truncated?, unexamined_above?, planner_exact?} =
      cond do
        is_integer(prompt_max) and window_hi >= prompt_max ->
          {false, false, unknown == []}

        is_integer(prompt_max) and window_hi < prompt_max ->
          {true, true, false}

        true ->
          case safe_max_payable_x(engine_state, pid, mana_cost, max_opts) do
            {:ok, cap, %{exact?: true}} when cap <= window_hi ->
              {false, false, unknown == []}

            {:ok, cap, %{exact?: true}} when cap > window_hi ->
              {true, true, false}

            {:error, :cannot_pay} ->
              {false, false, unknown == []}

            _ ->
              {true, true, false}
          end
      end

    %{
      verdicts: verdicts,
      reachable_values: reachable,
      unknown_values: unknown,
      unreachable_values: unreachable,
      unknown_reasons: unknown_reasons,
      truncated?: truncated?,
      unexamined_above?: unexamined_above?,
      exact_max?: planner_exact? and unknown == [] and not unexamined_above?
    }
  end

  defp probe_non_mana_optional(engine_state, pid, prompt_id, engine_opts) do
    engine_state
    |> Engine.handle_action(pid, {:respond, prompt_id, true}, engine_opts)
    |> LegalActions.reachability(pid, :commit)
  rescue
    e -> {:unknown, {:probe_exception, Exception.message(e)}}
  end

  defp safe_feasibility(engine_state, pid, opts) do
    PaymentPlanner.feasibility(engine_state, pid, opts)
  rescue
    e -> {:unsure, {:probe_exception, Exception.message(e)}}
  end

  defp safe_max_payable_x(engine_state, pid, mana_cost, opts) do
    PaymentPlanner.max_payable_x(engine_state, pid, mana_cost, opts)
  rescue
    e -> {:error, {:unsure, {:probe_exception, Exception.message(e)}}}
  end

  defp engine_opts(opts) do
    Keyword.take(opts, [:card_store, :valid_card_names])
  end
end
