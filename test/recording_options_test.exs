defmodule PremeAgents.RecordingOptionsTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Engine, ManaCost, Projection, TargetSpec}
  alias Preme.Deck.Pool
  alias PremeAgents.{DecisionClient, Demo, Replay}
  alias PremeAgents.Decks.Deck
  alias PremeAgents.Replay.Codec

  defp synthetic_two_play_setup do
    {:ok, r_cost} = ManaCost.parse("{R}")

    mountain = %CardDefinition{
      oracle_id: "recopt-mountain",
      name: "Mountain",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Mountain"],
      abilities: [],
      supported?: true
    }

    bolt = %CardDefinition{
      oracle_id: "recopt-bolt",
      name: "Quick Spark",
      layout: "normal",
      types: [:instant],
      mana_value: 1,
      mana_cost: r_cost,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
          effect: {:deal_damage, {:slot, :t1}, 2}
        }
      ],
      supported?: true
    }

    goblin = %CardDefinition{
      oracle_id: "recopt-goblin",
      name: "Quick Runner",
      layout: "normal",
      types: [:creature],
      mana_value: 1,
      mana_cost: r_cost,
      power: 2,
      toughness: 1,
      abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}],
      supported?: true
    }

    store = CardStore.new([mountain, bolt, goblin])
    pool = Pool.from_supported(store)
    {store, pool, mountain, bolt, goblin}
  end

  defp tied_pass_scorer(req) do
    answers =
      Map.new(req.questions, fn {qk, q} ->
        case q["type"] do
          "choice" ->
            crit = q["criteria"]
            keys = Map.keys(crit) |> Enum.sort()
            pass_key = Enum.find(keys, &(crit[&1] =~ ~r/Pass priority|Do not attack/i))

            probs =
              if pass_key != nil and length(keys) >= 3 do
                # Split active mass across non-pass plays so pass (0.36) wins raw
                # argmax, while anti_vote_split?: true sees p_pass <= 0.42,
                # non_pass_sum = 0.64 > p_pass, and best_p = 0.34 >= 0.25.
                [best_other | rest_other] = Enum.reject(keys, &(&1 == pass_key))
                rest_each = if rest_other == [], do: 0.0, else: 0.30 / length(rest_other)

                Map.new(keys, fn
                  ^pass_key -> {pass_key, 0.36}
                  ^best_other -> {best_other, 0.34}
                  k -> {k, rest_each}
                end)
              else
                [first | _] = keys
                Map.new(keys, fn k -> {k, if(k == first, do: 1.0, else: 0.0)} end)
              end

            {qk, %{"probabilities" => probs}}

          "noul" ->
            {qk, %{"noul" => 1.0}}

          "score" ->
            {qk, %{"score" => 3.0}}
        end
      end)

    {:ok, answers}
  end

  test "anti_vote_split? changes selection on tied priority and attacker offers" do
    {_store, _pool, mountain, bolt, goblin} = synthetic_two_play_setup()

    {:ok, st, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        players: %{
          "seat1" => %{
            battlefield: [%{card_def: mountain}],
            hand: [%{card_def: bolt}, %{card_def: goblin}]
          },
          "seat2" => %{}
        },
        seed: 11
      })

    proj = Projection.for_player(st, "seat1")
    legal = Engine.legal_actions(st, "seat1")

    ctx_on =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer: &tied_pass_scorer/1,
        anti_vote_split?: true,
        tactical_hints?: false
      )

    ctx_off =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer: &tied_pass_scorer/1,
        anti_vote_split?: false,
        tactical_hints?: false
      )

    {act_on, _trace_on, _} = DecisionClient.choose_action(proj, legal, [], ctx_on)
    {act_off, _trace_off, _} = DecisionClient.choose_action(proj, legal, [], ctx_off)

    assert act_off == :pass_priority
    assert act_on != :pass_priority

    # Also verify tied attacker plans (empty attack vs two active plans)
    {:ok, st_atk, _} =
      Engine.from_setup(%{
        turn_order: ["seat1", "seat2"],
        players: %{
          "seat1" => %{
            battlefield: [%{card_def: goblin}, %{card_def: %{goblin | name: "Runner B"}}]
          },
          "seat2" => %{}
        },
        seed: 12
      })

    proj_atk = Projection.for_player(st_atk, "seat1")
    cands = Enum.map(proj_atk.battlefield, & &1.object_id)

    atk_prompt = %{
      id: 99,
      kind: :declare_attackers,
      options: %{candidates: cands, valid_targets: [{:player, "seat2"}]}
    }

    {atk_on, _t1, _} = DecisionClient.answer_prompt(proj_atk, atk_prompt, [], ctx_on)
    {atk_off, _t2, _} = DecisionClient.answer_prompt(proj_atk, atk_prompt, [], ctx_off)

    assert atk_off == %{}
    assert map_size(atk_on) > 0
  end

  @tag :tmp_dir
  test "anti_vote_split?: false is recorded, survives Replay Codec roundtrip, and reconstructs identically",
       %{tmp_dir: dir} do
    {_store, _pool, mountain, bolt, goblin} = synthetic_two_play_setup()

    deck = %Deck{
      id: "recopt-aggro",
      name: "RecOpt Aggro",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: [
        %{card: mountain.name, count: 24},
        %{card: bolt.name, count: 18},
        %{card: goblin.name, count: 18}
      ],
      total_cards: 60
    }

    # Build a 60-card legal deck (<= 4 copies of non-basics)
    extras =
      for i <- 1..8 do
        %CardDefinition{
          oracle_id: "recopt-extra-#{i}",
          name: "Red Bear #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 1,
          mana_cost: goblin.mana_cost,
          power: 2,
          toughness: 1,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}],
          supported?: true
        }
      end

    store = CardStore.new([mountain, bolt, goblin | extras])
    pool = Pool.from_supported(store)

    deck = %{
      deck
      | cards:
          [
            %{card: mountain.name, count: 20},
            %{card: bolt.name, count: 4},
            %{card: goblin.name, count: 4}
          ] ++ Enum.map(extras, &%{card: &1.name, count: 4})
    }

    # Record with seat1 anti_vote_split?: false and seat2 default (true)
    {:ok, replay, diag} =
      PremeAgents.record_with_diagnostics(deck, deck,
        seed: 19,
        max_turns: 4,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts: [local_scorer: &tied_pass_scorer/1, anti_vote_split?: false],
        seat2_client_opts: [local_scorer: &tied_pass_scorer/1]
      )

    assert replay.unrecorded_options == []
    assert replay.decision_options["seat1"].anti_vote_split? == false
    assert replay.decision_options["seat2"].anti_vote_split? == true

    # Codec round-trip preserves explicit false
    path = Path.join(dir, "avs_false.json.gz")
    {:ok, _} = Replay.save!(replay, path)
    {:ok, loaded} = Replay.load(path)
    assert loaded.decision_options["seat1"].anti_vote_split? == false
    assert loaded.decision_options["seat2"].anti_vote_split? == true
    assert Replay.seat_decision_options(loaded, "seat1").anti_vote_split? == false
    assert Replay.seat_decision_options(loaded, "seat2").anti_vote_split? == true

    # Replay reconstruction using recorded decision_options reproduces exact action_log
    {:ok, replay2, diag2} =
      PremeAgents.record_with_diagnostics(deck, deck,
        seed: 19,
        max_turns: 4,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts:
          [local_scorer: &tied_pass_scorer/1] ++
            Map.to_list(Replay.seat_decision_options(loaded, "seat1")),
        seat2_client_opts:
          [local_scorer: &tied_pass_scorer/1] ++
            Map.to_list(Replay.seat_decision_options(loaded, "seat2"))
      )

    assert diag2.action_log == diag.action_log
    assert replay2.decision_options == loaded.decision_options

    # Whereas replaying seat1 with default anti_vote_split?: true diverges on the tied offer
    {:ok, _replay_true, diag_true} =
      PremeAgents.record_with_diagnostics(deck, deck,
        seed: 19,
        max_turns: 4,
        card_store: store,
        pool: pool,
        seat1_backend: :local,
        seat2_backend: :local,
        seat1_client_opts: [local_scorer: &tied_pass_scorer/1, anti_vote_split?: true],
        seat2_client_opts: [local_scorer: &tied_pass_scorer/1]
      )

    assert diag_true.action_log != diag.action_log

    # Top-level anti_vote_split?: false propagates to both seats
    {:ok, replay_top} =
      PremeAgents.record(deck, deck,
        seed: 19,
        max_turns: 2,
        anti_vote_split?: false,
        card_store: store,
        pool: pool
      )

    assert replay_top.decision_options["seat1"].anti_vote_split? == false
    assert replay_top.decision_options["seat2"].anti_vote_split? == false
  end

  test "historical recordings lacking anti_vote_split? decode faithfully and default to true" do
    {a, b, setup} = Demo.setup()
    {:ok, replay} = PremeAgents.record(a, b, [seed: 43, max_turns: 2] ++ setup)

    historical =
      Map.update!(replay, :decision_options, fn opts_by_seat ->
        Map.new(opts_by_seat, fn {seat, m} ->
          {seat, m |> Map.delete(:anti_vote_split?) |> Map.delete(:optional_x_sources)}
        end)
      end)

    bytes = Codec.encode_gzip!(historical)
    assert {:ok, decoded} = Replay.decode(bytes)

    # Decoding does not mutate the historical map (preserving hash/roundtrip checks)
    assert Map.delete(decoded, :file_size_bytes) == historical
    refute Map.has_key?(decoded.decision_options["seat1"], :anti_vote_split?)
    refute Map.has_key?(decoded.decision_options["seat1"], :optional_x_sources)

    # Effective seat options and DecisionClient.new_ctx cleanly supply historical defaults
    eff = Replay.seat_decision_options(decoded, "seat1")
    assert eff.anti_vote_split? == true
    assert eff.optional_x_sources == :auto
    assert eff.combat_math? == true
    assert eff.temperature == 0.0
    assert eff.debias_margin == 0.0

    ctx = DecisionClient.new_ctx(Map.to_list(decoded.decision_options["seat1"]))
    assert ctx.anti_vote_split? == true
    assert ctx.optional_x_sources == :auto
  end

  test "every DecisionClient.new_ctx option is accounted for and unrecorded options are flagged" do
    ctx_keys = DecisionClient.new_ctx([]) |> Map.keys() |> MapSet.new()

    recorded = MapSet.new(DecisionClient.recorded_option_keys())
    unrecorded = MapSet.new(DecisionClient.unrecorded_option_keys())

    # :rng comes from :seed (which is in unrecorded_option_keys)
    # Seat / provenance / runtime keys are explicitly listed below.
    seat_and_runtime =
      MapSet.new([
        :backend,
        :api_key,
        :model,
        :player_name,
        :tpm_limit,
        :pacer_pid,
        :http_fun,
        :local_scorer,
        :determinize_fn,
        :rng,
        :card_store,
        :stats
      ])

    covered = recorded |> MapSet.union(unrecorded) |> MapSet.union(seat_and_runtime)
    uncovered = MapSet.difference(ctx_keys, covered)

    assert MapSet.size(uncovered) == 0,
           "unclassified DecisionClient ctx keys: #{inspect(uncovered)}"

    # Passing newly guarded options flags them in replay.unrecorded_options
    {a, b, setup} = Demo.setup()

    {:ok, replay} =
      PremeAgents.record(
        a,
        b,
        [
          seed: 7,
          max_turns: 1,
          smart_pass?: false,
          seat1_client_opts: [shared_choice_mode: :debias, strategy_guide: "custom guide"],
          seat2_client_opts: [known_opp_hand: ["Shock"]]
        ] ++ setup
      )

    assert {"seat1", :shared_choice_mode} in replay.unrecorded_options
    assert {"seat1", :strategy_guide} in replay.unrecorded_options
    assert {"seat2", :known_opp_hand} in replay.unrecorded_options
    assert {"recorder", :smart_pass?} in replay.unrecorded_options
  end

  test "unpayable buyback cancellation preserves exact attempted vs applied actions and rollback links" do
    {:ok, zero_cost} = ManaCost.parse("{0}")

    mountain = %CardDefinition{
      oracle_id: "cancel-mountain",
      name: "Mountain",
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: ["Mountain"],
      abilities: [],
      supported?: true
    }

    buyback_bolt = %CardDefinition{
      oracle_id: "cancel-buyback-bolt",
      name: "Expensive Buyback Spark",
      layout: "normal",
      types: [:sorcery],
      mana_value: 0,
      mana_cost: zero_cost,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :buyback,
          cost: [{:mana, %{generic: 5}}]
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :spell,
          targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
          effect: {:deal_damage, {:slot, :t1}, 1}
        }
      ],
      supported?: true
    }

    fillers =
      for i <- 1..9 do
        %CardDefinition{
          oracle_id: "cancel-filler-#{i}",
          name: "Cancel Filler #{i}",
          layout: "normal",
          types: [:creature],
          mana_value: 0,
          mana_cost: zero_cost,
          power: 2,
          toughness: 1,
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}],
          supported?: true
        }
      end

    store = CardStore.new([mountain, buyback_bolt | fillers])
    pool = Pool.from_supported(store)

    deck = %Deck{
      id: "cancel-buyback-deck",
      name: "Cancel Buyback Deck",
      by: "Test",
      credit: "Test",
      category: :custom,
      cards:
        [
          %{card: mountain.name, count: 20},
          %{card: buyback_bolt.name, count: 4}
        ] ++ Enum.map(fillers, &%{card: &1.name, count: 4}),
      total_cards: 60
    }

    scorer = fn req ->
      answers =
        Map.new(req.questions, fn {qk, q} ->
          case q["type"] do
            "choice" ->
              crit = q["criteria"]
              keys = Map.keys(crit) |> Enum.sort()

              pick =
                Enum.find(keys, &(crit[&1] =~ "Expensive Buyback Spark")) ||
                  Enum.find(keys, &(crit[&1] =~ ~r/Keep|Play first|seat2/i)) ||
                  hd(keys)

              {qk, %{"probabilities" => Map.new(keys, &{&1, if(&1 == pick, do: 1.0, else: 0.0)})}}

            "noul" ->
              # Answer yes to buyback -> unpayable {5} -> :pay_mana_cancel substitution & rollback.
              {qk, %{"noul" => 0.9}}

            "score" ->
              {qk, %{"score" => 3.0}}
          end
        end)

      {:ok, answers}
    end

    # Try a few seeds to get Mountain + Expensive Buyback Spark in seat1's early hand
    {replay, diag} =
      Enum.find_value(1..30, fn seed ->
        {:ok, r, d} =
          PremeAgents.record_with_diagnostics(deck, deck,
            seed: seed,
            max_turns: 3,
            card_store: store,
            pool: pool,
            seat1_backend: :local,
            seat1_client_opts: [local_scorer: scorer],
            seat2_backend: :heuristic
          )

        has_cancel? =
          Enum.any?(r.beats, fn b ->
            b.decision && b.decision[:recovery] && b.decision.recovery.path == :pay_mana_cancel
          end)

        if has_cancel?, do: {r, d}, else: nil
      end)

    assert replay != nil, "expected an unpayable buyback :pay_mana_cancel beat"

    cancel_beat =
      Enum.find(replay.beats, fn b ->
        b.decision && b.decision[:recovery] && b.decision.recovery.path == :pay_mana_cancel
      end)

    d = cancel_beat.decision
    assert d.substituted? == true
    assert d.attempted_action != d.applied_action
    assert match?({:respond, _, :cancel}, d.applied_action)
    assert d.recovery.applied_action == d.applied_action
    assert d.recovery.rejections != []
    assert is_integer(d[:rolled_back_by])

    # Every cancelled attempt in diagnostics matches a rolled_back_by decision reference
    assert Replay.mark_rollbacks(replay, diag.attempts) == replay
  end
end
