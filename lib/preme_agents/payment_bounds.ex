defmodule PremeAgents.PaymentBounds do
  @moduledoc """
  Driver-boundary feasibility probes for `:choose_x`, `:choose_squad`, and
  `:pay_optional_cost` prompts built directly on PREME P9's
  `Preme.LegalActions.reachability/3` and `Preme.PaymentPlanner.feasibility/3`
  / `max_payable_x/4`.

  Returns strictly plain data (never `%Preme.GameState{}` or engine structs) so
  drivers can attach `:payment_bounds` to projected prompts before handing them
  to `PremeAgents.DecisionClient`.

  Invariants:
    * Keeps three-valued verdicts (`:reachable` / `:ok`, `{:unknown, reason}` /
      `{:unsure, reason}`, `:unreachable` / `{:error, reason}`) distinct.
    * Rescues probe exceptions as `{:unknown, {:probe_exception, msg}}` rather
      than turning failures into proven impossibility.
    * Probes the full bounded menu window without stopping at the first
      `:unreachable` value (preserving non-monotonic target predicates).
    * Distinguishes `:auto` execution limits from `:all_sources` (manual)
      feasibility on optional payments.
    * Sets `exact_max?: true` only when zero uncertainty and zero unexamined
      values remain above the proven range.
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
  Returns `true` only when `bounds` proves payment is impossible under all
  applicable policies with zero uncertainty and zero unexamined values.
  """
  @spec definitely_unpayable?(map() | nil) :: boolean()
  def definitely_unpayable?(%{definitely_unpayable?: true}), do: true
  def definitely_unpayable?(_), do: false

  @doc """
  Computes three-valued reachability bounds for a pending `:choose_x` prompt
  across `min..min(prompt_max, min + menu_limit)` using
  `Preme.LegalActions.reachability/3`.
  """
  @spec choose_x_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def choose_x_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    probe_integer_prompt(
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
  Computes three-valued reachability bounds for a pending `:choose_squad`
  prompt across `min..min(prompt_max, min + menu_limit)` (expanding up to
  `expand_limit` when the initial window leaves fewer than two candidate values
  and unexamined values remain) using `Preme.LegalActions.reachability/3`.
  """
  @spec choose_squad_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def choose_squad_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    probe_integer_prompt(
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
        verdict = probe_step(engine_state, pid, prompt.id, true, engine_opts)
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

  # --- Internal Helpers ---

  defp probe_integer_prompt(
         kind,
         engine_state,
         pid,
         prompt,
         default_limit,
         default_expand,
         opts
       ) do
    prompt_opts = Map.get(prompt, :options) || %{}
    min_val = Map.get(prompt_opts, :min, 0) || 0
    prompt_max = Map.get(prompt_opts, :max)
    menu_limit = Keyword.get(opts, :menu_limit, default_limit)
    expand_limit = Keyword.get(opts, :expand_limit, max(menu_limit, default_expand))
    engine_opts = engine_opts(opts)

    initial_hi = clamp_window_hi(min_val, menu_limit, prompt_max)
    expand_hi = clamp_window_hi(min_val, expand_limit, prompt_max)

    initial_probed =
      for n <- min_val..initial_hi do
        {n, probe_step(engine_state, pid, prompt.id, n, engine_opts)}
      end

    initial_candidates = Enum.count(initial_probed, fn {_n, v} -> v != :unreachable end)

    {_init_truncated?, init_unexamined?} =
      assess_upper_bound(kind, engine_state, pid, prompt, prompt_max, initial_hi)

    {probed, probed_max, expanded?} =
      if initial_candidates < 2 and init_unexamined? and expand_hi > initial_hi do
        extra =
          for n <- (initial_hi + 1)..expand_hi do
            {n, probe_step(engine_state, pid, prompt.id, n, engine_opts)}
          end

        {initial_probed ++ extra, expand_hi, true}
      else
        {initial_probed, initial_hi, false}
      end

    verdicts = Map.new(probed)

    reachable = for {n, :reachable} <- probed, do: n
    unknown = for {n, {:unknown, _}} <- probed, do: n
    unreachable = for {n, :unreachable} <- probed, do: n

    unknown_reasons =
      probed
      |> Enum.flat_map(fn
        {_n, {:unknown, r}} -> [r]
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.sort()

    {truncated?, unexamined_above?} =
      assess_upper_bound(kind, engine_state, pid, prompt, prompt_max, probed_max)

    has_unknown? = unknown != []
    proven? = not has_unknown? and not unexamined_above?
    exact_max? = proven? and reachable != []
    proven_unique? = proven? and length(reachable) == 1

    %{
      kind: kind,
      min: min_val,
      prompt_max: prompt_max,
      menu_limit: menu_limit,
      expand_limit: expand_limit,
      expanded?: expanded?,
      probed_max: probed_max,
      verdicts: verdicts,
      reachable_values: reachable,
      unknown_values: unknown,
      unreachable_values: unreachable,
      unknown_reasons: unknown_reasons,
      max_proven_value: List.last(reachable),
      has_unknown?: has_unknown?,
      truncated?: truncated?,
      unexamined_above?: unexamined_above?,
      proven?: proven?,
      proven_unique?: proven_unique?,
      exact_max?: exact_max?,
      definitely_unpayable?: reachable == [] and unknown == [] and not unexamined_above?
    }
  end

  defp clamp_window_hi(min_val, limit, prompt_max) do
    case prompt_max do
      m when is_integer(m) -> max(min_val, min(m, min_val + limit))
      _ -> max(min_val, min_val + limit)
    end
  end

  # Never infer `truncated?: false` from probing a single value above `window_hi`:
  # non-monotonic predicates (such as exact mana-value targeting) can have gaps
  # where `window_hi + 1` is `:unreachable` while a higher value is `:reachable`.
  defp assess_upper_bound(kind, engine_state, pid, prompt, prompt_max, window_hi) do
    cond do
      is_integer(prompt_max) and window_hi >= prompt_max ->
        {false, false}

      is_integer(prompt_max) and window_hi < prompt_max ->
        {true, true}

      kind == :choose_x ->
        case exact_pool_x_upper_bound(engine_state, pid, prompt) do
          {:exact, cap} when cap <= window_hi ->
            {false, false}

          {:exact, cap} when cap > window_hi ->
            {true, true}

          :unknown ->
            {true, true}
        end

      true ->
        {true, true}
    end
  end

  defp exact_pool_x_upper_bound(engine_state, pid, prompt) do
    # Only trust static mana_cost as a global upper bound when no external
    # battlefield/command/exile permanents can supply mana or cost discounts.
    zones = if is_map(engine_state.zones), do: engine_state.zones, else: nil

    empty_external_zones? =
      is_map(zones) and
        Map.get(zones, :battlefield, []) == [] and
        Map.get(zones, :command, []) == [] and
        Map.get(zones, :exile, []) == []

    case {empty_external_zones?, prompt_mana_cost(engine_state, prompt)} do
      {true, cost} when is_map(cost) ->
        try do
          case PaymentPlanner.max_payable_x(engine_state, pid, cost, sources: :all_sources) do
            {:ok, cap, %{exact?: true}} -> {:exact, cap}
            {:error, :cannot_pay} -> {:exact, -1}
            _ -> :unknown
          end
        rescue
          _ -> :unknown
        end

      _ ->
        :unknown
    end
  end

  defp prompt_mana_cost(engine_state, prompt) do
    prompt_opts = Map.get(prompt, :options) || %{}
    objects = engine_state.objects

    cond do
      is_map(prompt_opts[:mana_cost]) ->
        prompt_opts[:mana_cost]

      is_integer(prompt_opts[:source_object_id]) and is_map(objects) ->
        case Map.get(objects, prompt_opts[:source_object_id]) do
          %{base: %{mana_cost: cost}} when is_map(cost) -> cost
          _ -> nil
        end

      true ->
        nil
    end
  end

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

  defp probe_step(engine_state, pid, prompt_id, answer, engine_opts) do
    engine_state
    |> Engine.handle_action(pid, {:respond, prompt_id, answer}, engine_opts)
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
    case Keyword.get(opts, :card_store) do
      nil -> []
      store -> [card_store: store]
    end
  end
end
