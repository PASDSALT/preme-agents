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
  alias PremeAgents.SmartPass

  @valid_optional_x_policies [:auto, :lands_only, :all_sources]
  @structural_payment_errors [
    :game_finished,
    :no_pending_payment,
    :wrong_prompt_player,
    :player_lost,
    :prompt_id_mismatch,
    :invalid_prompt_id,
    :not_optional_x_payment,
    :invalid_source_policy
  ]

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
  Extracts PREME P13's projected `{:optional_amount, spec}` descriptor from a
  `:pay_optional_cost` prompt, keeping P12 announcement choices
  (`{:integer_range, _}`) and fixed optional costs (`{:boolean, _}`) distinct.

  Falls back to legacy `options: %{has_x?: true}` only when `:choice_spec` is
  absent (for hand-built prompts outside `Preme.Projection.describe_prompt/2`).
  """
  @spec optional_amount_spec(map()) :: {:ok, map()} | :error
  def optional_amount_spec(%{choice_spec: {:optional_amount, spec}}) when is_map(spec),
    do: {:ok, spec}

  def optional_amount_spec(%{choice_spec: _other}), do: :error

  def optional_amount_spec(%{kind: :pay_optional_cost, options: %{has_x?: true} = opts}) do
    {:ok,
     %{
       decline_values: [false, :decline],
       default_decline: false,
       min: normalize_min(Map.get(opts, :min)),
       max: Map.get(opts, :max),
       zero_distinct_from_decline?: true,
       mana_cost: Map.get(opts, :mana_cost) || %{X: 1},
       life_cost: Map.get(opts, :life_cost, 0),
       non_mana_payable?: Map.get(opts, :non_mana_payable?, true),
       pay_formats: [:pay_x, :auto_pay_x],
       auto_policies: [:auto, :lands_only],
       attempt_action: nil,
       attempt_policies: @valid_optional_x_policies
     }}
  end

  def optional_amount_spec(_prompt), do: :error

  @doc """
  Returns `true` when `prompt` is a projected optional-amount (`has_x?: true` /
  `{:optional_amount, _}`) `:pay_optional_cost` prompt.
  """
  @spec optional_x_prompt?(map()) :: boolean()
  def optional_x_prompt?(prompt), do: match?({:ok, _}, optional_amount_spec(prompt))

  @doc """
  Shared execution-semantics classifier for optional-`{X}` answers across
  `Recorder`, standalone drivers, and Studio consumers:

    * `{:attempt, answer}` — explicit P13 `:auto_pay_optional_x` tagged tuple
      (including malformed arities), dispatched straight to `Session`/`Attempt`
      and strictly fail-closed on error.
    * `{:respond_fail_closed, {:respond, prompt_id, answer}}` — explicit old
      `:auto_pay_x` / `:pay_x` forms, boolean `true`, or malformed non-decline
      answers on an optional-amount prompt; dispatched directly and strictly
      fail-closed without substituting decline, a smaller `X`, or a wider
      source policy.
    * `{:decline, {:respond, prompt_id, answer}}` — explicit deliberate decline
      (`false` or `:decline`) on an optional-amount prompt.
    * `:standard` — all fixed optional costs and non-optional prompts.
  """
  @spec classify_optional_x_answer(map(), term()) ::
          {:attempt, term()}
          | {:respond_fail_closed, term()}
          | {:decline, term()}
          | :standard
  def classify_optional_x_answer(prompt, answer) do
    cond do
      is_tuple(answer) and tuple_size(answer) >= 1 and elem(answer, 0) == :auto_pay_optional_x ->
        {:attempt, answer}

      optional_x_prompt?(prompt) ->
        if answer in optional_decline_values(prompt) do
          {:decline, {:respond, prompt.id, answer}}
        else
          {:respond_fail_closed, {:respond, prompt.id, answer}}
        end

      true ->
        :standard
    end
  end

  @doc """
  Builds the canonical `PaymentPlanner` `:source_filter` keyword option from
  `:manland_exclude_oid` and/or `:source_filter`, matching
  `Preme.Playtest.Attempt` identically so feasibility probing and execution
  always apply the exact same source exclusions.
  """
  @spec source_filter_opts(keyword()) :: keyword()
  def source_filter_opts(opts) when is_list(opts) do
    excluded = Keyword.get(opts, :manland_exclude_oid)
    custom = Keyword.get(opts, :source_filter)

    cond do
      is_integer(excluded) and is_function(custom, 3) ->
        [
          source_filter: fn obj, chars, ab ->
            obj.object_id != excluded and custom.(obj, chars, ab)
          end
        ]

      is_integer(excluded) ->
        [source_filter: fn obj, _, _ -> obj.object_id != excluded end]

      is_function(custom, 3) ->
        [source_filter: custom]

      true ->
        []
    end
  end

  @doc """
  Shared trusted-side prompt preparation for `PremeAgents.Recorder`,
  standalone `PremeAgents.Policy` drivers, and Studio consumers.

  Evaluates engine-forced trivial answers, attaches plain-data `:payment_bounds`
  via `enrich_prompt/4` (never leaking `%Preme.GameState{}`), checks
  engine-proven forced bounds (`forced_answer/1`), and optionally checks
  `SmartPass.strategic_shortcut_answer/1` when `smart_pass?: true` is passed.

  Returns a plain-data map separating proofs (`:engine_forced`), strategic
  shortcuts (`:strategic_shortcut`), and real model/policy decisions (`:decide`).
  """
  @spec prepare_prompt(GameState.t(), term(), map(), keyword()) :: %{
          prompt: map(),
          disposition: :decide | :engine_forced | :strategic_shortcut,
          forced_answer: {:ok, term()} | :none,
          reason: atom() | nil
        }
  def prepare_prompt(%GameState{} = engine_state, pid, prompt, opts \\ [])
      when is_map(prompt) and is_list(opts) do
    case SmartPass.forced_prompt_answer(prompt) do
      {:ok, ans} ->
        %{
          prompt: prompt,
          disposition: :engine_forced,
          forced_answer: {:ok, ans},
          reason: :trivial_answer
        }

      :none ->
        enriched = enrich_prompt(engine_state, pid, prompt, opts)

        case forced_answer(enriched) do
          {:ok, ans} ->
            %{
              prompt: enriched,
              disposition: :engine_forced,
              forced_answer: {:ok, ans},
              reason: forced_answer_reason(enriched, ans)
            }

          :none ->
            shortcut =
              if Keyword.get(opts, :smart_pass?, false),
                do: SmartPass.strategic_shortcut_answer(enriched),
                else: :none

            case shortcut do
              {:ok, ans} ->
                %{
                  prompt: enriched,
                  disposition: :strategic_shortcut,
                  forced_answer: {:ok, ans},
                  reason: :strategic_shortcut
                }

              :none ->
                %{
                  prompt: enriched,
                  disposition: :decide,
                  forced_answer: :none,
                  reason: nil
                }
            end
        end
    end
  end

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
        %{kind: :pay_optional_cost} = prompt,
        opts
      ) do
    bounds =
      if optional_x_prompt?(prompt) do
        optional_x_bounds(engine_state, pid, prompt, opts)
      else
        optional_cost_bounds(engine_state, pid, prompt, opts)
      end

    Map.put(prompt, :payment_bounds, bounds)
  end

  def enrich_prompt(_engine_state, _pid, prompt, _opts), do: prompt

  @doc """
  Returns `true` only when `bounds` proves payment/choice is impossible under
  all applicable policies with zero uncertainty and zero unexamined values.
  """
  @spec definitely_unpayable?(map() | nil) :: boolean()
  def definitely_unpayable?(%{error: err}) when not is_nil(err), do: false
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
    * `{:ok, default_decline}` (usually `false`) when `:pay_optional_cost` is
      `definitely_unpayable?`.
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

  def forced_answer(%{kind: :pay_optional_cost, payment_bounds: bounds} = prompt) do
    if definitely_unpayable?(bounds), do: {:ok, default_decline(prompt)}, else: :none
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
  Computes three-valued `:auto`, `:all_sources`, and optional `:lands_only`
  feasibility bounds for a pending optional-amount (`{:optional_amount, _}` /
  `has_x?: true`) `:pay_optional_cost` prompt using PREME's
  `Preme.PaymentPlanner.feasibility/3` and `max_payable_x/4`.

  Preserves `X = 0` as distinct from declining whenever allowed by the
  projected `optional_amount` descriptor (checking fixed mana/non-mana
  components at `X = 0` via PREME itself), keeps verified, unknown,
  policy-excluded, and out-of-window values distinct, reuses the exact same
  `:manland_exclude_oid` / `:source_filter` exclusions as execution, and
  returns an error bounds map (`definitely_unpayable?: false`) on structural or
  policy errors rather than misclassifying them as unpayable.
  """
  @spec optional_x_bounds(GameState.t(), term(), map(), keyword()) :: map()
  def optional_x_bounds(%GameState{} = engine_state, pid, prompt, opts \\ []) do
    menu_limit = Keyword.get(opts, :menu_limit, @default_x_menu_limit)
    requested_policy = Keyword.get(opts, :optional_x_sources, Keyword.get(opts, :sources, :auto))
    excluded_oid = Keyword.get(opts, :manland_exclude_oid)

    spec =
      case optional_amount_spec(prompt) do
        {:ok, s} -> s
        :error -> %{min: 0, max: nil, zero_distinct_from_decline?: true, mana_cost: %{X: 1}}
      end

    prompt_opts = Map.get(prompt, :options) || %{}
    raw_min = normalize_min(Map.get(spec, :min, Map.get(prompt_opts, :min)))
    zero_distinct? = Map.get(spec, :zero_distinct_from_decline?, true) == true
    prompt_min = if raw_min == 0 and not zero_distinct?, do: 1, else: raw_min
    prompt_max = Map.get(spec, :max, Map.get(prompt_opts, :max))
    mana_cost = Map.get(spec, :mana_cost) || Map.get(prompt_opts, :mana_cost) || %{X: 1}
    explicit_min = Keyword.get(opts, :min)

    window_lo =
      if is_integer(explicit_min) and explicit_min >= 0,
        do: max(prompt_min, explicit_min),
        else: prompt_min

    window_hi =
      case prompt_max do
        m when is_integer(m) -> min(m, window_lo + menu_limit)
        _ -> window_lo + menu_limit
      end

    unexamined_below? = window_lo > prompt_min
    values = if window_hi >= window_lo, do: Enum.to_list(window_lo..window_hi), else: []

    if requested_policy not in @valid_optional_x_policies do
      error_optional_x_bounds(
        prompt[:id],
        requested_policy,
        excluded_oid,
        prompt_min,
        prompt_max,
        window_lo,
        menu_limit,
        zero_distinct?,
        :invalid_source_policy
      )
    else
      base_planner_opts =
        [require_optional_x?: true] ++
          if(is_integer(prompt[:id]), do: [prompt_id: prompt.id], else: []) ++
          source_filter_opts(opts)

      check_x = List.first(values) || prompt_min

      case PaymentSpec.from_state(
             engine_state,
             pid,
             Keyword.put(base_planner_opts, :x_value, check_x)
           ) do
        {:error, reason} ->
          if structural_payment_error?(reason) do
            error_optional_x_bounds(
              prompt[:id],
              requested_policy,
              excluded_oid,
              prompt_min,
              prompt_max,
              window_lo,
              menu_limit,
              zero_distinct?,
              reason
            )
          else
            build_optional_x_bounds(
              engine_state,
              pid,
              prompt,
              requested_policy,
              excluded_oid,
              prompt_min,
              prompt_max,
              window_lo,
              window_hi,
              menu_limit,
              unexamined_below?,
              zero_distinct?,
              mana_cost,
              values,
              base_planner_opts
            )
          end

        {:ok, _spec} ->
          build_optional_x_bounds(
            engine_state,
            pid,
            prompt,
            requested_policy,
            excluded_oid,
            prompt_min,
            prompt_max,
            window_lo,
            window_hi,
            menu_limit,
            unexamined_below?,
            zero_distinct?,
            mana_cost,
            values,
            base_planner_opts
          )
      end
    end
  end

  defp build_optional_x_bounds(
         engine_state,
         pid,
         prompt,
         requested_policy,
         excluded_oid,
         prompt_min,
         prompt_max,
         window_lo,
         window_hi,
         menu_limit,
         unexamined_below?,
         zero_distinct?,
         mana_cost,
         values,
         base_planner_opts
       ) do
    auto =
      probe_optional_x_policy(
        engine_state,
        pid,
        values,
        mana_cost,
        prompt_max,
        window_hi,
        :auto,
        base_planner_opts
      )

    all =
      probe_optional_x_policy(
        engine_state,
        pid,
        values,
        mana_cost,
        prompt_max,
        window_hi,
        :all_sources,
        base_planner_opts
      )

    lands_only =
      if requested_policy == :lands_only do
        probe_optional_x_policy(
          engine_state,
          pid,
          values,
          mana_cost,
          prompt_max,
          window_hi,
          :lands_only,
          base_planner_opts
        )
      else
        nil
      end

    case first_probe_error([auto, all, lands_only]) do
      {:error, reason} ->
        error_optional_x_bounds(
          prompt[:id],
          requested_policy,
          excluded_oid,
          prompt_min,
          prompt_max,
          window_lo,
          menu_limit,
          zero_distinct?,
          reason
        )

      :ok ->
        active =
          case requested_policy do
            :all_sources -> all
            :lands_only -> lands_only
            :auto -> auto
          end

        manual_only = all.reachable_values -- auto.reachable_values
        policy_excluded = all.reachable_values -- active.reachable_values

        policy_excluded_unknown =
          (all.unknown_values -- active.reachable_values) -- active.unknown_values

        unknown_reasons =
          ([auto.unknown_reasons, all.unknown_reasons] ++
             if(lands_only, do: [lands_only.unknown_reasons], else: []))
          |> List.flatten()
          |> Enum.uniq()
          |> Enum.sort()

        has_unknown? =
          auto.unknown_values != [] or all.unknown_values != [] or
            (lands_only != nil and lands_only.unknown_values != [])

        unexamined_above? =
          auto.unexamined_above? or all.unexamined_above? or active.unexamined_above?

        out_of_window? = unexamined_below? or unexamined_above?
        truncated? = auto.truncated? or all.truncated? or active.truncated? or unexamined_below?

        definitely_unpayable? =
          auto.reachable_values == [] and auto.unknown_values == [] and
            all.reachable_values == [] and all.unknown_values == [] and
            not out_of_window?

        %{
          kind: :pay_optional_x,
          prompt_id: prompt[:id],
          source_policy: requested_policy,
          manland_exclude_oid: excluded_oid,
          prompt_min: prompt_min,
          prompt_max: prompt_max,
          window_min: window_lo,
          window_max: if(values == [], do: nil, else: window_hi),
          min: window_lo,
          probed_max: if(values == [], do: nil, else: window_hi),
          menu_limit: menu_limit,
          zero_allowed?: prompt_min == 0 and zero_distinct?,
          zero_auto_verdict: Map.get(auto.verdicts, 0),
          zero_all_verdict: Map.get(all.verdicts, 0),
          auto_verdicts: auto.verdicts,
          all_verdicts: all.verdicts,
          lands_only_verdicts: lands_only && lands_only.verdicts,
          auto_reachable_values: auto.reachable_values,
          auto_unknown_values: auto.unknown_values,
          auto_unreachable_values: auto.unreachable_values,
          all_reachable_values: all.reachable_values,
          all_unknown_values: all.unknown_values,
          all_unreachable_values: all.unreachable_values,
          lands_only_reachable_values: lands_only && lands_only.reachable_values,
          lands_only_unknown_values: lands_only && lands_only.unknown_values,
          lands_only_unreachable_values: lands_only && lands_only.unreachable_values,
          manual_only_values: manual_only,
          policy_excluded_values: policy_excluded,
          policy_excluded_unknown_values: policy_excluded_unknown,
          reachable_values: active.reachable_values,
          unknown_values: active.unknown_values,
          unreachable_values: active.unreachable_values,
          unknown_reasons: unknown_reasons,
          auto_max_proven: List.last(auto.reachable_values),
          all_max_proven: List.last(all.reachable_values),
          max_proven_value: List.last(active.reachable_values),
          auto_payable?: auto.reachable_values != [],
          all_sources_payable?: all.reachable_values != [],
          lands_only_payable?: lands_only != nil and lands_only.reachable_values != [],
          manual_only?: auto.reachable_values == [] and manual_only != [],
          has_unknown?: has_unknown?,
          auto_has_unknown?: auto.unknown_values != [],
          all_has_unknown?: all.unknown_values != [],
          lands_only_has_unknown?: lands_only != nil and lands_only.unknown_values != [],
          truncated?: truncated?,
          unexamined_below?: unexamined_below?,
          unexamined_above?: unexamined_above?,
          out_of_window?: out_of_window?,
          auto_exact_max?: auto.exact_max? and not unexamined_below?,
          all_exact_max?: all.exact_max? and not unexamined_below?,
          lands_only_exact_max?:
            lands_only != nil and lands_only.exact_max? and not unexamined_below?,
          exact_max?: auto.exact_max? and all.exact_max? and not out_of_window?,
          proven?: not has_unknown? and not out_of_window?,
          definitely_unpayable?: definitely_unpayable?,
          error: nil
        }
    end
  end

  defp error_optional_x_bounds(
         prompt_id,
         requested_policy,
         excluded_oid,
         prompt_min,
         prompt_max,
         window_lo,
         menu_limit,
         zero_distinct?,
         reason
       ) do
    %{
      kind: :pay_optional_x,
      prompt_id: prompt_id,
      source_policy: requested_policy,
      manland_exclude_oid: excluded_oid,
      prompt_min: prompt_min,
      prompt_max: prompt_max,
      window_min: window_lo,
      window_max: nil,
      min: window_lo,
      probed_max: nil,
      menu_limit: menu_limit,
      zero_allowed?: prompt_min == 0 and zero_distinct?,
      zero_auto_verdict: nil,
      zero_all_verdict: nil,
      auto_verdicts: %{},
      all_verdicts: %{},
      lands_only_verdicts: nil,
      auto_reachable_values: [],
      auto_unknown_values: [],
      auto_unreachable_values: [],
      all_reachable_values: [],
      all_unknown_values: [],
      all_unreachable_values: [],
      lands_only_reachable_values: nil,
      lands_only_unknown_values: nil,
      lands_only_unreachable_values: nil,
      manual_only_values: [],
      policy_excluded_values: [],
      policy_excluded_unknown_values: [],
      reachable_values: [],
      unknown_values: [],
      unreachable_values: [],
      unknown_reasons: [reason],
      auto_max_proven: nil,
      all_max_proven: nil,
      max_proven_value: nil,
      auto_payable?: false,
      all_sources_payable?: false,
      lands_only_payable?: false,
      manual_only?: false,
      has_unknown?: true,
      auto_has_unknown?: false,
      all_has_unknown?: false,
      lands_only_has_unknown?: false,
      truncated?: false,
      unexamined_below?: false,
      unexamined_above?: true,
      out_of_window?: true,
      auto_exact_max?: false,
      all_exact_max?: false,
      lands_only_exact_max?: false,
      exact_max?: false,
      proven?: false,
      definitely_unpayable?: false,
      error: reason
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
    filter_opts = source_filter_opts(opts)
    prompt_id_opt = if is_integer(prompt[:id]), do: [prompt_id: prompt.id], else: []

    case PaymentSpec.from_state(engine_state, pid, prompt_id_opt) do
      {:ok, _spec} ->
        auto_v =
          safe_feasibility(engine_state, pid, [sources: :auto] ++ prompt_id_opt ++ filter_opts)

        all_v =
          safe_feasibility(
            engine_state,
            pid,
            [sources: :all_sources] ++ prompt_id_opt ++ filter_opts
          )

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
          manland_exclude_oid: Keyword.get(opts, :manland_exclude_oid),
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

  # --- Optional Payment Helpers (P13 PaymentPlanner + PaymentSpec) ---

  defp optional_decline_values(prompt) do
    case optional_amount_spec(prompt) do
      {:ok, %{decline_values: [_ | _] = vals}} -> vals
      _ -> [false, :decline]
    end
  end

  defp default_decline(prompt) do
    case optional_amount_spec(prompt) do
      {:ok, %{default_decline: dec}} -> dec
      _ -> false
    end
  end

  defp forced_answer_reason(%{kind: kind, payment_bounds: %{proven_unique?: true}}, _ans)
       when kind in [:choose_x, :choose_squad],
       do: :proven_unique

  defp forced_answer_reason(%{kind: kind, payment_bounds: %{proven_impossible?: true}}, :cancel)
       when kind in [:choose_x, :choose_squad],
       do: :proven_impossible

  defp forced_answer_reason(%{kind: :pay_optional_cost}, _ans), do: :definitely_unpayable
  defp forced_answer_reason(_, _), do: :engine_forced

  defp structural_payment_error?(reason) when reason in @structural_payment_errors, do: true
  defp structural_payment_error?({:unknown_player, _}), do: true
  defp structural_payment_error?(_), do: false

  defp first_probe_error(results) do
    Enum.find_value(results, :ok, fn
      %{error: reason} when not is_nil(reason) -> {:error, reason}
      _ -> nil
    end)
  end

  defp probe_optional_x_policy(
         engine_state,
         pid,
         values,
         mana_cost,
         prompt_max,
         window_hi,
         policy,
         base_planner_opts
       ) do
    probed =
      for x <- values do
        opts = Keyword.merge(base_planner_opts, x_value: x, sources: policy)
        {x, safe_feasibility(engine_state, pid, opts)}
      end

    structural_err =
      Enum.find_value(probed, fn
        {_x, {:error, reason}} -> if structural_payment_error?(reason), do: reason, else: nil
        _ -> nil
      end)

    if structural_err != nil do
      %{error: structural_err}
    else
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
        error: nil,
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
