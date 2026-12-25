defmodule PremeAgents.D10DecisionAttributionTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Engine, ManaCost, Prompt, TargetSpec}
  alias Preme.Deck.Pool
  alias Preme.Playtest.{Reproducer, Session}
  alias PremeAgents.{Decision, DecisionAttribution, Recorder, Replay}
  alias PremeAgents.Decks.Deck

  defp parse_mana!(str) do
    {:ok, cost} = ManaCost.parse(str)
    cost
  end

  defp basic_land(id, name, subtype) do
    %CardDefinition{
      oracle_id: id,
      name: name,
      layout: "normal",
      types: [:land],
      supertypes: [:basic],
      subtypes: [subtype],
      abilities: [],
      supported?: true
    }
  end

  defp buyback_divide_cards(prefix, count) do
    one_red = parse_mana!("{R}")
    five = parse_mana!("{5}")

    for i <- 1..count do
      %CardDefinition{
        oracle_id: "#{prefix}-bb-#{i}",
        name: "D10 Buyback Divide #{i}",
        layout: "normal",
        types: [:sorcery],
        mana_value: 1,
        mana_cost: one_red,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :buyback, cost: [{:mana, five}]},
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}]},
                count: {:range, 1, 2},
                divide: 2
              }
            ],
            effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
          }
        ],
        supported?: true
      }
    end
  end

  defp wall_cards(prefix, count, toughness \\ 5) do
    zero = parse_mana!("{0}")

    for i <- 1..count do
      %CardDefinition{
        oracle_id: "#{prefix}-wall-#{i}",
        name: "D10 Stone Wall #{i}",
        layout: "normal",
        types: [:creature],
        mana_value: 0,
        mana_cost: zero,
        power: 0,
        toughness: toughness,
        abilities: [],
        supported?: true
      }
    end
  end

  defp haste_finishers(prefix, count, power) do
    zero = parse_mana!("{0}")

    for i <- 1..count do
      %CardDefinition{
        oracle_id: "#{prefix}-haste-#{i}",
        name: "D10 Swift Finisher #{i}",
        layout: "normal",
        types: [:creature],
        mana_value: 0,
        mana_cost: zero,
        power: power,
        toughness: 2,
        abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:haste]}],
        supported?: true
      }
    end
  end

  defp deck(id, name, entries) do
    total = Enum.sum(Enum.map(entries, &elem(&1, 1)))

    %Deck{
      id: id,
      name: name,
      by: "Test",
      credit: "Test",
      category: :custom,
      cards: Enum.map(entries, fn {card, n} -> %{card: card.name, count: n} end),
      total_cards: total
    }
  end

  defp pick_matching(criteria, pred) do
    {k, _} = Enum.find(criteria, fn {_k, desc} -> pred.(desc) end) || hd(Map.to_list(criteria))
    probs = Map.new(criteria, fn {kk, _} -> {kk, if(kk == k, do: 1.0, else: 0.0)} end)
    %{"choice" => k, "probabilities" => probs}
  end

  # Mirrors PremeMl.RecordingGate.align/2 invariants so we verify ML consumer compatibility directly.
  defp assert_recording_gate_alignment!(replay, attempts) do
    groups = Enum.group_by(attempts, & &1.decision_ref) |> Map.delete(nil)
    ds = for %{decision: d} <- replay.beats, is_map(d), do: d
    refs = Enum.map(ds, & &1.id)

    assert length(ds) == replay.result.decision_count
    assert length(ds) == map_size(groups)
    assert Enum.sort(refs) == Enum.sort(Map.keys(groups))
    assert Replay.mark_rollbacks(replay, attempts) == replay

    sub_count = Enum.count(ds, & &1.substituted?)
    assert replay.result.substitutions == sub_count

    for d <- ds do
      group = Map.fetch!(groups, d.id)
      first = hd(group)

      proposed =
        first.action == d.attempted_action or
          (first.action == :auto_pay_optional and
             d.attempted_action == {:respond, first.prompt_id, true})

      assert proposed,
             "decision #{d.id}: first attempt #{inspect(first.action)} != attempted #{inspect(d.attempted_action)}"

      assert first.player_id == d.player_id
      assert d.substituted? == (d.recovery != nil)

      unless d.substituted? or d[:rolled_back_by] != nil do
        accepted =
          Enum.any?(
            group,
            &(&1.player_id == d.player_id and &1.action == d.applied_action and
                &1.outcome == :ok)
          )

        assert first.outcome == :ok
        assert first.action == d.applied_action
        assert accepted
      end
    end
  end

  # --- 1. Unit tests for strict causal proof & stale references ---

  describe "DecisionAttribution strict continuation proofs" do
    test "opens, resolves, and advances across open announcement steps while rejecting stale, opponent, autonomous, and rolled-back states" do
      mountain = basic_land("da-mtn", "Mountain", "Mountain")
      [bb] = buyback_divide_cards("da", 1)
      [wall] = wall_cards("da", 1)
      store = CardStore.new([mountain, bb, wall])

      {:ok, gs0, _} =
        Engine.from_setup(%{
          turn_order: ["seat1", "seat2"],
          active_player_id: "seat1",
          phase: :precombat_main,
          players: %{
            "seat1" => %{battlefield: [%{card_def: mountain}], hand: [%{card_def: bb}]},
            "seat2" => %{battlefield: [%{card_def: wall}]}
          },
          seed: 1
        })

      bb_oid = hd(Preme.Zones.ids(gs0, {:hand, "seat1"}))

      wall_oid =
        hd(
          Enum.filter(
            Preme.Zones.ids(gs0, :battlefield),
            &(gs0.objects[&1].controller_id == "seat2")
          )
        )

      # Step 1: seat1 casts spell (decision 10) -> :choose_buyback
      {{:ok, gs1, _}, rec1, sess1} =
        Session.run(Session.new(), gs0, "seat1", {:cast_spell, bb_oid, %{using: :normal}},
          card_store: store,
          source: :policy,
          decision_ref: 10
        )

      p1 = gs1.pending_prompt
      assert p1.kind == :choose_buyback
      cont1 = DecisionAttribution.open(10, "seat1", gs1, sess1, rec1)
      assert cont1.decision_id == 10
      assert cont1.prompt_id == p1.id
      assert cont1.player_id == "seat1"
      assert cont1.root_attempt == rec1.attempt_index
      assert DecisionAttribution.resolve(cont1, gs1, sess1, "seat1", p1) == 10

      # Stale / mismatched checks must fail closed to nil:
      # (a) wrong player (opponent input)
      assert DecisionAttribution.resolve(cont1, gs1, sess1, "seat2", p1) == nil

      assert DecisionAttribution.resolve(%{cont1 | player_id: "seat2"}, gs1, sess1, "seat1", p1) ==
               nil

      # (b) stale prompt_id
      assert DecisionAttribution.resolve(
               %{cont1 | prompt_id: p1.id + 99},
               gs1,
               sess1,
               "seat1",
               p1
             ) == nil

      assert DecisionAttribution.resolve(cont1, gs1, sess1, "seat1", %{p1 | id: p1.id + 99}) ==
               nil

      # (c) wrong action_id
      assert DecisionAttribution.resolve(
               %{cont1 | action_id: {:spell, -1}},
               gs1,
               sess1,
               "seat1",
               p1
             ) == nil

      # (d) wrong root_attempt or empty session frames (e.g. after rollback / abandoned frame)
      assert DecisionAttribution.resolve(%{cont1 | root_attempt: 999}, gs1, sess1, "seat1", p1) ==
               nil

      assert DecisionAttribution.resolve(cont1, gs1, %{sess1 | frames: []}, "seat1", p1) == nil
      # (e) non-announcement / autonomous prompt
      auto_prompt = %Prompt{
        id: p1.id,
        player_id: "seat1",
        kind: :declare_attackers,
        message: "Declare attackers",
        options: %{candidates: []},
        continuation: {Preme.Combat, :handle_declare_attackers, %{}}
      }

      assert DecisionAttribution.resolve(
               cont1,
               %{gs1 | pending_prompt: auto_prompt},
               sess1,
               "seat1",
               auto_prompt
             ) == nil

      assert DecisionAttribution.open(
               10,
               "seat1",
               %{gs1 | pending_prompt: auto_prompt},
               sess1,
               rec1
             ) == nil

      assert DecisionAttribution.open(nil, "seat1", gs1, sess1, rec1) == nil

      assert DecisionAttribution.open(10, "seat1", gs1, sess1, %{
               rec1
               | outcome: {:cancelled, %{}}
             }) == nil

      # Step 2: new decision 11 chooses buyback=true -> :choose_targets
      {{:ok, gs2, _}, rec2, sess2} =
        Session.run(sess1, gs1, "seat1", {:respond, p1.id, true},
          card_store: store,
          source: :policy,
          decision_ref: 11
        )

      p2 = gs2.pending_prompt
      assert p2.kind == :choose_targets
      # Old cont1 (stale prompt_id p1.id) no longer resolves on p2!
      assert DecisionAttribution.resolve(cont1, gs2, sess2, "seat1", p2) == nil

      cont2 = DecisionAttribution.open(11, "seat1", gs2, sess2, rec2)
      assert cont2.decision_id == 11
      assert cont2.prompt_id == p2.id
      assert DecisionAttribution.resolve(cont2, gs2, sess2, "seat1", p2) == 11

      # Step 3: automatic :choose_targets -> advances cont2 to :divide_among_targets
      {{:ok, gs3, _}, rec3, sess3} =
        Session.run(sess2, gs2, "seat1", {:respond, p2.id, [{:object, wall_oid}]},
          card_store: store,
          source: :auto_prompt,
          decision_ref: 11
        )

      p3 = gs3.pending_prompt
      assert p3.kind == :divide_among_targets
      cont3 = DecisionAttribution.advance(cont2, 11, "seat1", gs3, sess3, rec3)
      assert cont3.decision_id == 11
      assert cont3.prompt_id == p3.id
      assert DecisionAttribution.resolve(cont3, gs3, sess3, "seat1", p3) == 11
      # Advancing with mismatched decision_id fails closed
      assert DecisionAttribution.advance(cont2, 10, "seat1", gs3, sess3, rec3) == nil

      # Step 4: automatic :divide_among_targets -> advances cont3 to :pay_mana
      {{:ok, gs4, _}, rec4, sess4} =
        Session.run(sess3, gs3, "seat1", {:respond, p3.id, %{{:object, wall_oid} => 2}},
          card_store: store,
          source: :auto_prompt,
          decision_ref: 11
        )

      p4 = gs4.pending_prompt
      assert p4.kind == :pay_mana
      cont4 = DecisionAttribution.advance(cont3, 11, "seat1", gs4, sess4, rec4)
      assert cont4.decision_id == 11
      assert cont4.prompt_id == p4.id
      assert DecisionAttribution.resolve(cont4, gs4, sess4, "seat1", p4) == 11

      # Step 5: cancellation rolls back and clears session frames -> advance returns nil
      {{:ok, gs5, _}, rec5, sess5} =
        Session.run(sess4, gs4, "seat1", {:respond, p4.id, :cancel},
          card_store: store,
          source: :auto_cancel,
          decision_ref: 11
        )

      assert match?(
               {:cancelled, %{root_attempt: 1, rolled_back_attempts: [1, 2, 3, 4]}},
               rec5.outcome
             )

      assert sess5.frames == []
      assert gs5.pending_prompt == nil
      assert DecisionAttribution.advance(cont4, 11, "seat1", gs5, sess5, rec5) == nil
      assert DecisionAttribution.resolve(cont4, gs5, sess5, "seat1", p4) == nil
    end
  end

  # --- 2. End-to-end multi-auto-step cancelled & successful payment on BOTH seats ---

  describe "Recorder attribution across multiple automatic prompts" do
    @tag :tmp_dir
    test "preserves causal linkage through auto targets and division for cancelled and successful payment on both seats, with exact callbacks and ML alignment",
         %{tmp_dir: dir} do
      mountain = basic_land("both-mtn", "D10 Mountain", "Mountain")
      bbs = buyback_divide_cards("both", 4)
      walls = wall_cards("both", 5)
      store = CardStore.new([mountain | bbs ++ walls])
      pool = Pool.from_supported(store)

      caster_deck =
        deck(
          "both-caster",
          "D10 Caster",
          [{mountain, 44}] ++ Enum.map(bbs, &{&1, 4})
        )

      wall_deck =
        deck(
          "both-walls",
          "D10 Walls",
          [{mountain, 40}] ++ Enum.map(walls, &{&1, 4})
        )

      make_caster_scorer = fn active_seat, buyback_prob ->
        fn req ->
          answers =
            Map.new(req.questions, fn {qk, q} ->
              ans =
                case {q["type"], req.kind} do
                  {"noul", :mulligan} ->
                    %{"noul" => 0.99}

                  {"noul", :choose_buyback} ->
                    %{"noul" => buyback_prob}

                  {"choice", :play_draw} ->
                    # Let the wall seat go first so 1 wall is on board when caster plays turn 1
                    pred =
                      if active_seat == "seat1",
                        do: &String.contains?(&1, "Draw first"),
                        else: &String.contains?(&1, "Play first")

                    pick_matching(q["criteria"], pred)

                  {"choice", :priority} ->
                    crit = q["criteria"]

                    cond do
                      Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Mountain") end) ->
                        pick_matching(crit, &String.contains?(&1, "D10 Mountain"))

                      Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Buyback Divide") end) ->
                        pick_matching(crit, &String.contains?(&1, "D10 Buyback Divide"))

                      true ->
                        pick_matching(crit, &String.contains?(&1, "Pass priority"))
                    end

                  {"choice", _} ->
                    pick_matching(q["criteria"], fn _ -> true end)

                  {"noul", _} ->
                    %{"noul" => 0.1}

                  {"score", _} ->
                    %{"score" => 2}
                end

              {qk, ans}
            end)

          {:ok, answers}
        end
      end

      make_wall_scorer = fn wall_seat ->
        fn req ->
          answers =
            Map.new(req.questions, fn {qk, q} ->
              ans =
                case {q["type"], req.kind} do
                  {"noul", :mulligan} ->
                    %{"noul" => 0.99}

                  {"choice", :play_draw} ->
                    pick_matching(q["criteria"], &String.contains?(&1, "Play first"))

                  {"choice", :priority} ->
                    creatures =
                      Enum.count(
                        req.proj.battlefield,
                        &(&1.controller_id == wall_seat and :creature in &1.types)
                      )

                    if creatures == 0 and
                         Enum.any?(q["criteria"], fn {_, d} ->
                           String.contains?(d, "D10 Stone Wall")
                         end) do
                      pick_matching(q["criteria"], &String.contains?(&1, "D10 Stone Wall"))
                    else
                      pick_matching(q["criteria"], &String.contains?(&1, "Pass priority"))
                    end

                  {"choice", _} ->
                    pick_matching(q["criteria"], fn _ -> true end)

                  {"noul", _} ->
                    %{"noul" => 0.1}

                  {"score", _} ->
                    %{"score" => 2}
                end

              {qk, ans}
            end)

          {:ok, answers}
        end
      end

      for {caster_seat, d1, d2, s1_opts, s2_opts} <- [
            {"seat1", caster_deck, wall_deck,
             [local_scorer: make_caster_scorer.("seat1", 0.95), tactical_hints?: false],
             [local_scorer: make_wall_scorer.("seat2")]},
            {"seat2", wall_deck, caster_deck, [local_scorer: make_wall_scorer.("seat1")],
             [local_scorer: make_caster_scorer.("seat2", 0.95), tactical_hints?: false]}
          ] do
        parent = self()

        {:ok, replay, diag} =
          Recorder.record_with_diagnostics(d1, d2,
            seed: 1,
            max_turns: 3,
            card_store: store,
            pool: pool,
            seat1_backend: :local,
            seat2_backend: :local,
            seat1_client_opts: s1_opts,
            seat2_client_opts: s2_opts,
            on_attempt: fn rec -> send(parent, {:att, caster_seat, rec}) end,
            on_progress: fn ev -> send(parent, {:prog, caster_seat, ev}) end
          )

        assert diag.findings == []
        assert diag.substitutions >= 1
        assert replay.result.substitutions == diag.substitutions
        assert_recording_gate_alignment!(replay, diag.attempts)

        # Verify on_progress fired exactly once per policy decision (never for automatic steps)
        prog_events = drain_tagged(:prog, caster_seat)
        assert length(prog_events) == replay.result.decision_count

        # Verify on_attempt fired :started + completed for every attempt with identical decision_ref
        att_events = drain_tagged(:att, caster_seat)
        completed_from_sink = Enum.reject(att_events, &(&1.outcome == :started))
        assert completed_from_sink == diag.attempts

        # Locate the cancelled buyback-divide chain for caster_seat
        cancel_atts =
          Enum.filter(diag.attempts, fn a ->
            a.player_id == caster_seat and a.source == :auto_cancel and
              a.prompt_kind == :pay_mana and match?({:cancelled, _}, a.outcome)
          end)

        assert length(cancel_atts) == diag.substitutions

        for cancel_att <- cancel_atts do
          ref = cancel_att.decision_ref
          assert is_integer(ref)
          group = Enum.filter(diag.attempts, &(&1.decision_ref == ref))

          # Chain under `ref`: policy :choose_buyback -> auto :choose_targets -> auto :divide_among_targets -> auto_pay (errors) -> auto_cancel
          assert hd(group).source == :policy
          assert hd(group).prompt_kind == :choose_buyback

          assert Enum.any?(
                   group,
                   &(&1.source == :auto_prompt and &1.prompt_kind == :choose_targets)
                 )

          assert Enum.any?(
                   group,
                   &(&1.source == :auto_prompt and &1.prompt_kind == :divide_among_targets)
                 )

          assert Enum.any?(group, &(&1.source == :auto_pay and &1.prompt_kind == :pay_mana))
          assert List.last(group) == cancel_att

          # The owning :choose_buyback beat is substituted with :pay_mana_cancel
          bb_beat = Enum.find(replay.beats, &(&1.decision && &1.decision.id == ref))
          assert bb_beat.decision.kind == :choose_buyback
          assert bb_beat.decision.player_id == caster_seat
          assert bb_beat.decision.substituted? == true
          assert bb_beat.decision.recovery.path == :pay_mana_cancel
          assert bb_beat.decision.applied_action == cancel_att.action
          assert bb_beat.decision.rolled_back_by == cancel_att.attempt_index

          # The earlier priority cast beat is rolled back but NOT marked substituted
          {:cancelled, %{root_attempt: root_idx}} = cancel_att.outcome
          root_att = Enum.find(diag.attempts, &(&1.attempt_index == root_idx))
          assert root_att.decision_ref != ref

          root_beat =
            Enum.find(replay.beats, &(&1.decision && &1.decision.id == root_att.decision_ref))

          assert root_beat.decision.substituted? == false
          assert root_beat.decision.recovery == nil
          assert root_beat.decision.rolled_back_by == cancel_att.attempt_index
        end

        # Autonomous prompts (:opening_hand, :declare_attackers, :declare_blockers) and :auto_pass MUST have decision_ref == nil
        for a <- diag.attempts do
          if a.source == :auto_pass or
               (a.source == :auto_prompt and
                  a.prompt_kind in [:opening_hand, :declare_attackers, :declare_blockers]) do
            assert a.decision_ref == nil,
                   "autonomous attempt #{inspect(a)} unexpectedly carried decision_ref"
          end
        end

        # Replay codec roundtrip + Reproducer v4 verification
        replay_path = Path.join(dir, "#{caster_seat}_cancel.json.gz")
        assert {:ok, _} = Replay.save!(replay, replay_path)
        assert {:ok, loaded} = Replay.load(replay_path)
        assert Map.delete(loaded, :file_size_bytes) == replay

        etf =
          Reproducer.save_bundle(dir, diag.decks, diag, %{
            card_store_digest: diag.card_store_digest
          })

        assert {:clean, _} = Reproducer.verify_bundle(etf, store)
      end

      # Also verify successful payment through nil-trace buyback shortcut + auto targets + auto division!
      {:ok, ok_replay, ok_diag} =
        Recorder.record_with_diagnostics(caster_deck, wall_deck,
          seed: 1,
          max_turns: 3,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [
            local_scorer: make_caster_scorer.("seat1", 0.05),
            tactical_hints?: true
          ],
          seat2_client_opts: [local_scorer: make_wall_scorer.("seat2")]
        )

      assert ok_diag.findings == []
      assert ok_diag.substitutions == 0
      assert_recording_gate_alignment!(ok_replay, ok_diag.attempts)

      pay_ok =
        Enum.find(ok_diag.attempts, fn a ->
          a.player_id == "seat1" and a.source == :auto_pay and a.prompt_kind == :pay_mana and
            a.outcome == :ok
        end)

      assert pay_ok != nil
      assert is_integer(pay_ok.decision_ref)

      ok_group = Enum.filter(ok_diag.attempts, &(&1.decision_ref == pay_ok.decision_ref))

      assert Enum.map(ok_group, &{&1.source, &1.prompt_kind}) == [
               {:policy, nil},
               {:auto_prompt, :choose_buyback},
               {:auto_prompt, :choose_targets},
               {:auto_prompt, :divide_among_targets},
               {:auto_pay, :pay_mana}
             ]

      # Automatic steps produced ZERO extra decision beats
      refute Enum.any?(
               ok_replay.beats,
               &(&1.decision &&
                   &1.decision.kind in [:choose_buyback, :targets, :divide_among_targets])
             )
    end
  end

  # --- 3. Retries + exactly-once accounting ---

  describe "retries and exactly-once substitution accounting" do
    @tag :tmp_dir
    test "retried prompt decision followed by auto targets/division and cancelled payment merges rejections and counts substitutions exactly once",
         %{tmp_dir: dir} do
      mountain = basic_land("retry-mtn", "D10 Mountain", "Mountain")
      bbs = buyback_divide_cards("retry", 4)
      walls = wall_cards("retry", 5)
      store = CardStore.new([mountain | bbs ++ walls])
      pool = Pool.from_supported(store)

      caster_deck =
        deck("retry-caster", "Retry Caster", [{mountain, 44}] ++ Enum.map(bbs, &{&1, 4}))

      wall_deck =
        deck("retry-walls", "Retry Walls", [{mountain, 40}] ++ Enum.map(walls, &{&1, 4}))

      caster_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"noul", :choose_buyback} ->
                  %{"noul" => 0.95}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Draw first"))

                {"choice", :priority} ->
                  crit = q["criteria"]

                  cond do
                    Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Mountain") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Mountain"))

                    Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Buyback Divide") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Buyback Divide"))

                    true ->
                      pick_matching(crit, &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      wall_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Play first"))

                {"choice", :priority} ->
                  creatures =
                    Enum.count(
                      req.proj.battlefield,
                      &(&1.controller_id == "seat2" and :creature in &1.types)
                    )

                  if creatures == 0 and
                       Enum.any?(q["criteria"], fn {_, d} ->
                         String.contains?(d, "D10 Stone Wall")
                       end) do
                    pick_matching(q["criteria"], &String.contains?(&1, "D10 Stone Wall"))
                  else
                    pick_matching(q["criteria"], &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      # Case A: Inject bogus answer on first :choose_buyback -> Recorder falls back to `false` ->
      # continues through :choose_targets (:auto_prompt) -> :divide_among_targets (:auto_prompt) -> :pay_mana (:ok)!
      injected_ok = :ets.new(:d10_retry_ok, [:set, :public])

      {:ok, retry_ok_replay, retry_ok_diag} =
        Recorder.record_with_diagnostics(caster_deck, wall_deck,
          seed: 1,
          max_turns: 2,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [local_scorer: caster_scorer, tactical_hints?: false],
          seat2_client_opts: [local_scorer: wall_scorer],
          decision_override: fn
            :prompt, "seat1", %{kind: :choose_buyback}, proposed ->
              if :ets.insert_new(injected_ok, {:done, true}), do: :bogus_buyback, else: proposed

            _, _, _, proposed ->
              proposed
          end
        )

      assert_recording_gate_alignment!(retry_ok_replay, retry_ok_diag.attempts)

      retry_ok_beat =
        Enum.find(retry_ok_replay.beats, fn b ->
          b.decision && b.decision.kind == :choose_buyback &&
            match?({:respond, _, :bogus_buyback}, b.decision.attempted_action)
        end)

      assert retry_ok_beat != nil
      ref_ok = retry_ok_beat.decision.id
      assert retry_ok_beat.decision.substituted? == true
      assert retry_ok_beat.decision.recovery.path == :prompt_fallback
      assert retry_ok_beat.decision[:rolled_back_by] == nil

      ok_group = Enum.filter(retry_ok_diag.attempts, &(&1.decision_ref == ref_ok))

      assert Enum.map(ok_group, &{&1.source, &1.prompt_kind, &1.outcome}) |> Enum.take(2) == [
               {:policy, :choose_buyback, {:error, :invalid_buyback_choice}},
               {:fallback, :choose_buyback, :ok}
             ]

      assert Enum.any?(
               ok_group,
               &(&1.source == :auto_prompt and &1.prompt_kind == :choose_targets)
             )

      assert Enum.any?(
               ok_group,
               &(&1.source == :auto_prompt and &1.prompt_kind == :divide_among_targets)
             )

      assert Enum.any?(
               ok_group,
               &(&1.source == :auto_pay and &1.prompt_kind == :pay_mana and &1.outcome == :ok)
             )

      # Case A2: Retried modal prompt -> fallback picks mode 1 (unpayable {4}{R}) ->
      # :choose_targets (:auto_prompt) -> :divide_among_targets (:auto_prompt) -> :pay_mana CANCEL!
      # Proves BOTH rejections (prompt retry + pay_mana) merge and substitutions increments ONCE!
      five_red_modal = parse_mana!("{4}{R}")

      modal_divides =
        for i <- 1..4 do
          %CardDefinition{
            oracle_id: "retry-modal-#{i}",
            name: "D10 Modal Divide #{i}",
            layout: "normal",
            types: [:sorcery],
            mana_value: 5,
            mana_cost: five_red_modal,
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                modes: [
                  %Preme.ModeSpec{
                    id: 1,
                    label: "Distribute 2 damage",
                    targets: [
                      %TargetSpec{
                        id: :t1,
                        filter: {:and, [:permanent, {:type, :creature}]},
                        count: {:range, 1, 2},
                        divide: 2
                      }
                    ],
                    effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
                  },
                  %Preme.ModeSpec{
                    id: 2,
                    label: "Gain 1 life",
                    targets: [],
                    effect: {:change_life, :gain, :controller, 1}
                  }
                ],
                mode_count: 1
              }
            ],
            supported?: true
          }
        end

      store_m = CardStore.new([mountain | modal_divides ++ walls])
      pool_m = Pool.from_supported(store_m)

      modal_deck =
        deck("retry-modal", "Retry Modal", [{mountain, 44}] ++ Enum.map(modal_divides, &{&1, 4}))

      modal_flags = :ets.new(:d10_retry_modal, [:set, :public])

      {:ok, rm_replay, rm_diag} =
        Recorder.record_with_diagnostics(modal_deck, wall_deck,
          seed: 1,
          max_turns: 2,
          card_store: store_m,
          pool: pool_m,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [
            local_scorer: fn req ->
              if req.kind == :priority and req.proj.turn_number == 2 and req.proj.stack == [] do
                h =
                  Enum.find(
                    req.proj.players["seat1"].hand,
                    &String.starts_with?(&1.name, "D10 Modal Divide")
                  )

                if h, do: :ets.insert(modal_flags, {:cast_oid, h.object_id})
              end

              caster_scorer.(req)
            end
          ],
          seat2_client_opts: [local_scorer: wall_scorer],
          decision_override: fn
            :priority, "seat1", _legal, proposed ->
              case :ets.lookup(modal_flags, :cast_oid) do
                [{:cast_oid, oid}] ->
                  if :ets.insert_new(modal_flags, {:cast_fired, true}),
                    do: {:cast_spell, oid, %{using: :normal}},
                    else: proposed

                [] ->
                  proposed
              end

            :prompt, "seat1", %{kind: :choose_modes}, proposed ->
              if :ets.insert_new(modal_flags, {:mode_bad, true}), do: [99], else: proposed

            _, _, _, proposed ->
              proposed
          end
        )

      assert_recording_gate_alignment!(rm_replay, rm_diag.attempts)

      # Exactly ONE substitution even though the same decision triggered BOTH :prompt_fallback AND :pay_mana_cancel!
      assert rm_diag.substitutions == 1
      assert rm_replay.result.substitutions == 1

      rm_cancel =
        Enum.find(rm_diag.attempts, &(&1.source == :auto_cancel and &1.prompt_kind == :pay_mana))

      assert rm_cancel != nil
      assert is_integer(rm_cancel.decision_ref)

      rm_group = Enum.filter(rm_diag.attempts, &(&1.decision_ref == rm_cancel.decision_ref))

      assert Enum.map(rm_group, &{&1.source, &1.prompt_kind}) == [
               {:policy, :choose_modes},
               {:fallback, :choose_modes},
               {:auto_prompt, :choose_targets},
               {:auto_prompt, :divide_among_targets},
               {:auto_pay, :pay_mana},
               {:auto_pay, :pay_mana},
               {:auto_cancel, :pay_mana}
             ]

      rm_beat =
        Enum.find(rm_replay.beats, &(&1.decision && &1.decision.id == rm_cancel.decision_ref))

      assert rm_beat.decision.kind == :modes
      assert rm_beat.decision.substituted? == true
      assert rm_beat.decision.recovery.path == :pay_mana_cancel
      assert match?({:respond, _, [99]}, rm_beat.decision.attempted_action)
      assert rm_beat.decision.applied_action == rm_cancel.action
      assert rm_beat.decision.rolled_back_by == rm_cancel.attempt_index
      # Merged rejections: 1 invalid mode rejection + 2 auto_pay rejections = 3
      assert length(rm_beat.decision.recovery.rejections) == 3

      rm_etf =
        Reproducer.save_bundle(dir, rm_diag.decks, rm_diag, %{
          card_store_digest: rm_diag.card_store_digest
        })

      assert {:clean, _} = Reproducer.verify_bundle(rm_etf, store_m)

      # Case B: Direct priority cast of unpayable {4}{R} divide spell via override ->
      # :choose_targets (:auto_prompt) -> :divide_among_targets (:auto_prompt) -> :pay_mana CANCEL!
      # Proves direct priority cast attribution without an intermediate policy prompt.
      five_red = parse_mana!("{4}{R}")

      expensive_divides =
        for i <- 1..4 do
          %CardDefinition{
            oracle_id: "direct-div-#{i}",
            name: "D10 Expensive Divide #{i}",
            layout: "normal",
            types: [:sorcery],
            mana_value: 5,
            mana_cost: five_red,
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                targets: [
                  %TargetSpec{
                    id: :t1,
                    filter: {:and, [:permanent, {:type, :creature}]},
                    count: {:range, 1, 2},
                    divide: 2
                  }
                ],
                effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
              }
            ],
            supported?: true
          }
        end

      store2 = CardStore.new([mountain | expensive_divides ++ walls])
      pool2 = Pool.from_supported(store2)

      exp_deck =
        deck(
          "exp-div",
          "Expensive Divide",
          [{mountain, 44}] ++ Enum.map(expensive_divides, &{&1, 4})
        )

      cast_injected = :ets.new(:d10_direct_cast, [:set, :public])

      {:ok, direct_replay, direct_diag} =
        Recorder.record_with_diagnostics(exp_deck, wall_deck,
          seed: 1,
          max_turns: 2,
          card_store: store2,
          pool: pool2,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [local_scorer: caster_scorer],
          seat2_client_opts: [local_scorer: wall_scorer],
          decision_override: fn
            :priority, "seat1", _legal, proposed ->
              # On seat1's turn after wall is on board, try casting an unpayable Expensive Divide from hand
              if proposed == :pass_priority do
                proposed
              else
                proposed
              end

            _, _, _, proposed ->
              proposed
          end
        )

      # Ensure we test the exact direct-cast path by overriding seat1's priority pass when holding Expensive Divide
      exp_oid_from_diag =
        direct_diag.decks["seat1"]
        |> Enum.find_index(&String.starts_with?(&1.name, "D10 Expensive Divide"))

      assert is_integer(exp_oid_from_diag)

      {:ok, direct_replay2, direct_diag2} =
        Recorder.record_with_diagnostics(exp_deck, wall_deck,
          seed: 1,
          max_turns: 2,
          card_store: store2,
          pool: pool2,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [
            local_scorer: fn req ->
              if req.kind == :priority and req.proj.turn_number == 2 and req.proj.stack == [] do
                hand_exp =
                  Enum.find(
                    req.proj.players["seat1"].hand,
                    &String.starts_with?(&1.name, "D10 Expensive Divide")
                  )

                if hand_exp, do: :ets.insert(cast_injected, {:target_oid, hand_exp.object_id})
              end

              caster_scorer.(req)
            end
          ],
          seat2_client_opts: [local_scorer: wall_scorer],
          decision_override: fn
            :priority, "seat1", _legal, proposed ->
              case :ets.lookup(cast_injected, :target_oid) do
                [{:target_oid, oid}] ->
                  if :ets.insert_new(cast_injected, {:fired, true}),
                    do: {:cast_spell, oid, %{using: :normal}},
                    else: proposed

                [] ->
                  proposed
              end

            _, _, _, proposed ->
              proposed
          end
        )

      assert_recording_gate_alignment!(direct_replay2, direct_diag2.attempts)
      assert direct_diag2.substitutions == 1
      assert direct_replay2.result.substitutions == 1

      cancel_att = Enum.find(direct_diag2.attempts, &(&1.source == :auto_cancel))
      assert cancel_att != nil
      assert is_integer(cancel_att.decision_ref)

      direct_group =
        Enum.filter(direct_diag2.attempts, &(&1.decision_ref == cancel_att.decision_ref))

      assert Enum.map(direct_group, &{&1.source, &1.prompt_kind}) == [
               {:policy, nil},
               {:auto_prompt, :choose_targets},
               {:auto_prompt, :divide_among_targets},
               {:auto_pay, :pay_mana},
               {:auto_pay, :pay_mana},
               {:auto_cancel, :pay_mana}
             ]

      cast_beat =
        Enum.find(
          direct_replay2.beats,
          &(&1.decision && &1.decision.id == cancel_att.decision_ref)
        )

      assert cast_beat.decision.kind == :priority
      assert cast_beat.decision.substituted? == true
      assert cast_beat.decision.recovery.path == :pay_mana_cancel
      assert cast_beat.decision.applied_action == cancel_att.action
      assert cast_beat.decision.rolled_back_by == cancel_att.attempt_index
      assert length(cast_beat.decision.recovery.rejections) == 2

      # Verify Reproducer replays this exact bundle cleanly
      etf =
        Reproducer.save_bundle(dir, direct_diag2.decks, direct_diag2, %{
          card_store_digest: direct_diag2.card_store_digest
        })

      assert {:clean, _} = Reproducer.verify_bundle(etf, store2)
      _ = direct_replay
    end
  end

  # --- 4. Autonomous on-cast triggers, hybrid auto-prompt / auto-cancel, abandoned prompts & old bundle replay ---

  describe "autonomous triggers, hybrid auto-cancel, abandoned prompts, visibility, and compatibility" do
    @tag :tmp_dir
    test "autonomous on-cast trigger targets and division stay decision_ref: nil after spell commits",
         %{tmp_dir: dir} do
      zero = parse_mana!("{0}")
      mountain = basic_land("trig-mtn", "D10 Mountain", "Mountain")
      walls = wall_cards("trig", 5)

      watchers =
        for i <- 1..4 do
          %CardDefinition{
            oracle_id: "trig-watch-#{i}",
            name: "D10 Cast Divider #{i}",
            layout: "normal",
            types: [:enchantment],
            mana_value: 0,
            mana_cost: zero,
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :triggered,
                event: :cast_spell,
                caster: :you,
                filter: :any,
                condition: nil,
                source_zones: [:battlefield],
                targets: [
                  %TargetSpec{
                    id: :t1,
                    filter: {:and, [:permanent, {:type, :creature}]},
                    count: {:range, 1, 2},
                    divide: 2
                  }
                ],
                effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
              }
            ],
            supported?: true
          }
        end

      free_pings =
        for i <- 1..4 do
          %CardDefinition{
            oracle_id: "trig-ping-#{i}",
            name: "D10 Free Ping #{i}",
            layout: "normal",
            types: [:sorcery],
            mana_value: 0,
            mana_cost: zero,
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                effect: {:change_life, :gain, :controller, 1}
              }
            ],
            supported?: true
          }
        end

      store = CardStore.new([mountain | walls ++ watchers ++ free_pings])
      pool = Pool.from_supported(store)

      d1 =
        deck(
          "trig-d1",
          "Trig Caster",
          [{mountain, 28}] ++ Enum.map(watchers, &{&1, 4}) ++ Enum.map(free_pings, &{&1, 4})
        )

      d2 = deck("trig-d2", "Trig Walls", [{mountain, 40}] ++ Enum.map(walls, &{&1, 4}))

      s1_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Draw first"))

                {"choice", :priority} ->
                  crit = q["criteria"]

                  has_watcher? =
                    Enum.any?(
                      req.proj.battlefield,
                      &(&1.controller_id == "seat1" and :enchantment in &1.types)
                    )

                  cond do
                    not has_watcher? and
                        Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Cast Divider") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Cast Divider"))

                    has_watcher? and
                        Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Free Ping") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Free Ping"))

                    true ->
                      pick_matching(crit, &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      s2_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Play first"))

                {"choice", :priority} ->
                  creatures =
                    Enum.count(
                      req.proj.battlefield,
                      &(&1.controller_id == "seat2" and :creature in &1.types)
                    )

                  if creatures == 0 and
                       Enum.any?(q["criteria"], fn {_, d} ->
                         String.contains?(d, "D10 Stone Wall")
                       end) do
                    pick_matching(q["criteria"], &String.contains?(&1, "D10 Stone Wall"))
                  else
                    pick_matching(q["criteria"], &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      {:ok, replay, diag} =
        Recorder.record_with_diagnostics(d1, d2,
          seed: 1,
          max_turns: 3,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [local_scorer: s1_scorer],
          seat2_client_opts: [local_scorer: s2_scorer]
        )

      assert diag.findings == []
      assert diag.substitutions == 0
      assert_recording_gate_alignment!(replay, diag.attempts)

      # Confirm the on-cast trigger ACTUALLY fired automatic :choose_targets + :divide_among_targets
      trig_targets =
        Enum.filter(
          diag.attempts,
          &(&1.source == :auto_prompt and &1.prompt_kind == :choose_targets)
        )

      trig_divides =
        Enum.filter(
          diag.attempts,
          &(&1.source == :auto_prompt and &1.prompt_kind == :divide_among_targets)
        )

      assert trig_targets != []
      assert trig_divides != []

      # Because these belong to an AUTONOMOUS triggered ability (not an announcement continuation),
      # EVERY ONE MUST have decision_ref == nil!
      assert Enum.all?(trig_targets, &is_nil(&1.decision_ref))
      assert Enum.all?(trig_divides, &is_nil(&1.decision_ref))

      # Smart passes (:auto_pass) also MUST have decision_ref == nil!
      auto_passes = Enum.filter(diag.attempts, &(&1.source == :auto_pass))
      assert auto_passes != []
      assert Enum.all?(auto_passes, &is_nil(&1.decision_ref))

      # Legacy bundle replay compatibility: stripping decision_ref on auto steps still verifies cleanly!
      legacy_diag = %{
        diag
        | attempts:
            Enum.map(diag.attempts, fn a ->
              if a.source in [:auto_prompt, :auto_pay, :auto_cancel],
                do: %{a | decision_ref: nil},
                else: a
            end)
      }

      etf =
        Reproducer.save_bundle(dir, legacy_diag.decks, legacy_diag, %{
          card_store_digest: legacy_diag.card_store_digest
        })

      assert {:clean, _} = Reproducer.verify_bundle(etf, store)
    end

    @tag :tmp_dir
    test "hybrid auto-narrowing and engine-forced auto_cancel attribute cleanly, abandoned prompt stays clean, and Decision.scorer sees no hidden state",
         %{tmp_dir: dir} do
      mountain = basic_land("hyb-mtn", "D10 Mountain", "Mountain")
      {:ok, hybrid_cost} = ManaCost.parse("{R/W}")

      hybrids =
        for i <- 1..4 do
          %CardDefinition{
            oracle_id: "hyb-spell-#{i}",
            name: "D10 Hybrid Bolt #{i}",
            layout: "normal",
            types: [:sorcery],
            mana_value: 1,
            mana_cost: hybrid_cost,
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                effect: {:change_life, :gain, :controller, 1}
              }
            ],
            supported?: true
          }
        end

      store = CardStore.new([mountain | hybrids])
      pool = Pool.from_supported(store)
      hyb_deck = deck("hyb-d", "Hybrid Deck", [{mountain, 44}] ++ Enum.map(hybrids, &{&1, 4}))
      mtn_deck = deck("hyb-m", "Mountain Deck", [{mountain, 60}])

      # Verify Decision.scorer visibility isolation while playing a hybrid spell through narrow_hybrid_prompt -> apply_hybrid_and_drain!
      parent = self()

      selector =
        Decision.scorer(fn menu ->
          refute Map.has_key?(menu.view, :engine_state)
          refute Map.has_key?(menu.view, :active_continuation)
          opp = if menu.view.viewer_id == "seat1", do: "seat2", else: "seat1"
          assert match?(%{count: _}, menu.view.players[opp].hand)
          send(parent, {:menu_checked, menu.view.viewer_id, menu.kind})

          idx =
            Enum.find_index(menu.labels, &String.contains?(&1, "Play first")) ||
              Enum.find_index(menu.labels, &(&1 == "Yes")) ||
              Enum.find_index(menu.labels, &String.contains?(&1, "D10 Mountain")) ||
              Enum.find_index(menu.labels, &String.contains?(&1, "D10 Hybrid Bolt")) ||
              Enum.find_index(menu.labels, &String.contains?(&1, "Pass priority")) ||
              0

          idx + 1
        end)

      {:ok, hyb_replay, hyb_diag} =
        Recorder.record_with_diagnostics(hyb_deck, mtn_deck,
          seed: 1,
          max_turns: 3,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :heuristic,
          seat1_client_opts: [local_scorer: selector]
        )

      assert hyb_diag.findings == []
      assert hyb_diag.substitutions == 0
      assert_recording_gate_alignment!(hyb_replay, hyb_diag.attempts)
      assert_received {:menu_checked, "seat1", :priority}

      # Find a hybrid cast that went through narrow_hybrid_prompt -> apply_hybrid_and_drain
      hyb_auto =
        Enum.find(
          hyb_diag.attempts,
          &(&1.source == :auto_prompt and &1.prompt_kind == :choose_hybrid)
        )

      assert hyb_auto != nil
      assert is_integer(hyb_auto.decision_ref)

      hyb_group = Enum.filter(hyb_diag.attempts, &(&1.decision_ref == hyb_auto.decision_ref))

      assert Enum.map(hyb_group, &{&1.source, &1.prompt_kind}) == [
               {:policy, nil},
               {:auto_prompt, :choose_hybrid},
               {:auto_pay, :pay_mana}
             ]

      # Abandoned prompt: stop right after casting (mid-announcement at max_steps) -> no corrupted substitution!
      cast_step = hd(hyb_group).step_after

      {:ok, ab_replay, ab_diag} =
        Recorder.record_with_diagnostics(hyb_deck, mtn_deck,
          seed: 1,
          max_steps: cast_step,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :heuristic,
          seat1_client_opts: [local_scorer: selector]
        )

      assert ab_diag.status == :step_limit
      assert ab_diag.substitutions == 0
      assert_recording_gate_alignment!(ab_replay, ab_diag.attempts)

      # Unpayable hybrid forced-cancel via cancel_unpayable_prompt (0 mana available -> :auto_cancel attributed!)
      unpay_flag = :ets.new(:d10_hyb_unpay, [:set, :public])

      {:ok, hc_replay, hc_diag} =
        Recorder.record_with_diagnostics(hyb_deck, mtn_deck,
          seed: 1,
          max_turns: 2,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :heuristic,
          seat1_client_opts: [
            local_scorer: fn req ->
              if req.kind == :priority and req.proj.turn_number == 1 do
                h =
                  Enum.find(
                    req.proj.players["seat1"].hand,
                    &String.starts_with?(&1.name, "D10 Hybrid Bolt")
                  )

                if h, do: :ets.insert(unpay_flag, {:oid, h.object_id})
              end

              selector.(req)
            end
          ],
          decision_override: fn
            :priority, "seat1", _legal, proposed ->
              case :ets.lookup(unpay_flag, :oid) do
                [{:oid, oid}] ->
                  if :ets.insert_new(unpay_flag, {:fired, true}),
                    do: {:cast_spell, oid, %{using: :normal}},
                    else: proposed

                [] ->
                  proposed
              end

            _, _, _, proposed ->
              proposed
          end
        )

      assert_recording_gate_alignment!(hc_replay, hc_diag.attempts)
      assert hc_diag.substitutions == 1

      hc_cancel =
        Enum.find(
          hc_diag.attempts,
          &(&1.source == :auto_cancel and &1.prompt_kind == :choose_hybrid)
        )

      assert hc_cancel != nil
      assert is_integer(hc_cancel.decision_ref)

      hc_beat =
        Enum.find(hc_replay.beats, &(&1.decision && &1.decision.id == hc_cancel.decision_ref))

      assert hc_beat.decision.substituted? == true
      assert hc_beat.decision.recovery.path == :auto_prompt_cancel
      assert hc_beat.decision.recovery.reason == :no_payable_hybrid
      assert hc_beat.decision.applied_action == hc_cancel.action
      assert hc_beat.decision.rolled_back_by == hc_cancel.attempt_index

      # Codec round-trip preserves :auto_prompt_cancel and :no_payable_hybrid
      hc_path = Path.join(dir, "hybrid_cancel.json.gz")
      assert {:ok, _} = Replay.save!(hc_replay, hc_path)
      assert {:ok, hc_loaded} = Replay.load(hc_path)
      assert Map.delete(hc_loaded, :file_size_bytes) == hc_replay

      etf =
        Reproducer.save_bundle(dir, hc_diag.decks, hc_diag, %{
          card_store_digest: hc_diag.card_store_digest
        })

      assert {:clean, _} = Reproducer.verify_bundle(etf, store)
    end

    test "opponent forced prompt after seat1 spell resolves stays decision_ref: nil and Recorder.play/3 preserves accounting" do
      zero = parse_mana!("{0}")
      mountain = basic_land("opp-mtn", "D10 Mountain", "Mountain")

      pokes =
        for i <- 1..10 do
          %CardDefinition{
            oracle_id: "opp-poke-#{i}",
            name: "D10 Hand Poke #{i}",
            layout: "normal",
            types: [:sorcery],
            mana_value: 0,
            mana_cost: zero,
            abilities: [
              %{
                id: {:line, 1},
                line: 1,
                kind: :spell,
                effect: {:discard_cards, :each_opponent, 1}
              }
            ],
            supported?: true
          }
        end

      store = CardStore.new([mountain | pokes])
      pool = Pool.from_supported(store)
      d1 = deck("opp-d1", "Poke Deck", [{mountain, 20}] ++ Enum.map(pokes, &{&1, 4}))
      d2 = deck("opp-d2", "Lands Deck", [{mountain, 60}])

      s1_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Play first"))

                {"choice", :priority} ->
                  crit = q["criteria"]

                  if Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Hand Poke") end) do
                    pick_matching(crit, &String.contains?(&1, "D10 Hand Poke"))
                  else
                    pick_matching(crit, &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      s2_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case q["type"] do
                "noul" -> %{"noul" => 0.99}
                "choice" -> pick_matching(q["criteria"], fn _ -> true end)
                "score" -> %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      {:ok, replay, diag} =
        Recorder.record_with_diagnostics(d1, d2,
          seed: 1,
          max_turns: 2,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [local_scorer: s1_scorer],
          seat2_client_opts: [local_scorer: s2_scorer]
        )

      assert diag.findings == []
      assert_recording_gate_alignment!(replay, diag.attempts)

      # Opponent forced discard (7 identical Mountains -> client nil-trace dedup shortcut) MUST stay :auto_prompt with decision_ref: nil!
      opp_discards =
        Enum.filter(diag.attempts, &(&1.player_id == "seat2" and &1.prompt_kind == :discard))

      assert opp_discards != []

      for att <- opp_discards do
        assert att.source == :auto_prompt
        assert att.decision_ref == nil
      end

      # Recorder.play/3 (recording?: false) succeeds with identical result accounting
      assert {:ok, play_result} =
               Recorder.play(d1, d2,
                 seed: 1,
                 max_turns: 2,
                 card_store: store,
                 pool: pool,
                 seat1_backend: :local,
                 seat2_backend: :local,
                 seat1_client_opts: [local_scorer: s1_scorer],
                 seat2_client_opts: [local_scorer: s2_scorer]
               )

      assert play_result.substitutions == diag.substitutions
      assert play_result.decision_count == replay.result.decision_count
    end
  end

  # --- 5. Unscripted decisive ML-consumable synthetic fixture ---

  describe "ML-consumable synthetic fixture" do
    @tag :tmp_dir
    test "unscripted decisive win game exercises both cancelled and successful auto-prompt-chained payments cleanly",
         %{tmp_dir: dir} do
      mountain = basic_land("ml-mtn", "D10 Mountain", "Mountain")
      bbs = buyback_divide_cards("ml", 4)
      finishers = haste_finishers("ml", 4, 5)
      walls = wall_cards("ml", 5, 5)
      store = CardStore.new([mountain | bbs ++ finishers ++ walls])
      pool = Pool.from_supported(store)

      d1 =
        deck(
          "d10-ml-caster",
          "D10 ML Caster",
          [{mountain, 28}] ++ Enum.map(bbs, &{&1, 4}) ++ Enum.map(finishers, &{&1, 4})
        )

      d2 = deck("d10-ml-walls", "D10 ML Walls", [{mountain, 40}] ++ Enum.map(walls, &{&1, 4}))

      # Seat1 says Yes to buyback on turn 2 (unpayable -> auto targets -> auto divide -> cancel & rollback),
      # then says No to buyback on later turns (payable -> auto targets -> auto divide -> auto_pay :ok),
      # and finishes decisively with haste attackers (no decision_override -> scripted?: false!).
      s1_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"noul", :choose_buyback} ->
                  %{"noul" => if(req.proj.turn_number <= 2, do: 0.95, else: 0.05)}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Draw first"))

                {"choice", :attackers} ->
                  pick_matching(q["criteria"], &String.starts_with?(&1, "Attack"))

                {"choice", :priority} ->
                  crit = q["criteria"]

                  cond do
                    Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Mountain") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Mountain"))

                    Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Buyback Divide") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Buyback Divide"))

                    Enum.any?(crit, fn {_, d} -> String.contains?(d, "D10 Swift Finisher") end) ->
                      pick_matching(crit, &String.contains?(&1, "D10 Swift Finisher"))

                    true ->
                      pick_matching(crit, &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      s2_scorer = fn req ->
        answers =
          Map.new(req.questions, fn {qk, q} ->
            ans =
              case {q["type"], req.kind} do
                {"noul", :mulligan} ->
                  %{"noul" => 0.99}

                {"choice", :play_draw} ->
                  pick_matching(q["criteria"], &String.contains?(&1, "Play first"))

                {"choice", :blockers} ->
                  pick_matching(q["criteria"], &String.starts_with?(&1, "Do not block"))

                {"choice", :priority} ->
                  creatures =
                    Enum.count(
                      req.proj.battlefield,
                      &(&1.controller_id == "seat2" and :creature in &1.types)
                    )

                  if creatures == 0 and
                       Enum.any?(q["criteria"], fn {_, d} ->
                         String.contains?(d, "D10 Stone Wall")
                       end) do
                    pick_matching(q["criteria"], &String.contains?(&1, "D10 Stone Wall"))
                  else
                    pick_matching(q["criteria"], &String.contains?(&1, "Pass priority"))
                  end

                {"choice", _} ->
                  pick_matching(q["criteria"], fn _ -> true end)

                {"noul", _} ->
                  %{"noul" => 0.1}

                {"score", _} ->
                  %{"score" => 2}
              end

            {qk, ans}
          end)

        {:ok, answers}
      end

      {:ok, replay, diag} =
        Recorder.record_with_diagnostics(d1, d2,
          id: "d10-ml-fixture-g01",
          matchup_id: "d10-ml-fixture",
          seed: 7,
          max_turns: 20,
          card_store: store,
          pool: pool,
          seat1_backend: :local,
          seat2_backend: :local,
          seat1_client_opts: [local_scorer: s1_scorer, tactical_hints?: false],
          seat2_client_opts: [local_scorer: s2_scorer]
        )

      assert replay.result.scripted? == false
      assert replay.result.outcome == "win"
      assert replay.result.winner_player_id == "seat1"
      assert diag.status == :finished
      assert diag.outcome == {:win, "seat1"}
      assert diag.findings == []
      assert diag.substitutions >= 1
      assert_recording_gate_alignment!(replay, diag.attempts)

      # Both cancelled AND successful auto-prompt-chained payments occurred in the same decisive game!
      cancelled_refs =
        for a <- diag.attempts,
            a.source == :auto_cancel and a.prompt_kind == :pay_mana,
            do: a.decision_ref

      paid_refs =
        for a <- diag.attempts,
            a.source == :auto_pay and a.prompt_kind == :pay_mana and a.outcome == :ok,
            do: a.decision_ref

      assert cancelled_refs != []
      assert paid_refs != []
      assert Enum.all?(cancelled_refs, &is_integer/1)
      assert Enum.all?(paid_refs, &is_integer/1)

      # Roundtrip both .json.gz and .etf v4 bundle cleanly
      replay_path = Path.join(dir, "d10-ml-fixture.json.gz")
      assert {:ok, _} = Replay.save!(replay, replay_path)
      assert {:ok, loaded} = Replay.load(replay_path)
      assert Map.delete(loaded, :file_size_bytes) == replay

      etf =
        Reproducer.save_bundle(dir, diag.decks, diag, %{
          game_id: replay.id,
          matchup_id: replay.matchup_id,
          card_store_digest: diag.card_store_digest,
          provenance: diag.provenance,
          replay_sha256:
            :crypto.hash(:sha256, File.read!(replay_path)) |> Base.encode16(case: :lower)
        })

      assert {:clean, steps} = Reproducer.verify_bundle(etf, store)
      assert steps == diag.steps
    end
  end

  defp drain_tagged(tag, seat, acc \\ []) do
    receive do
      {^tag, ^seat, item} -> drain_tagged(tag, seat, [item | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
