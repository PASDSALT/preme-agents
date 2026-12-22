defmodule PremeAgents.RecorderFailureRecoveryTest do
  use ExUnit.Case, async: true

  alias Preme.Playtest.Reproducer
  alias PremeAgents.{Demo, Replay}

  @tag :tmp_dir
  test "record_with_diagnostics captures v4 attempts, write-ahead sink, and verifies cleanly via Reproducer",
       %{tmp_dir: dir} do
    {a, b, setup} = Demo.setup()
    parent = self()

    opts =
      [
        seed: 43,
        on_attempt: fn rec -> send(parent, {:attempt, rec}) end
      ] ++ setup

    assert {:ok, replay, diag} = PremeAgents.record_with_diagnostics(a, b, opts)
    assert diag.status == :finished
    assert diag.findings == []
    assert diag.substitutions == 0
    assert diag.attempts != []
    assert diag.card_store_digest == Preme.CardStore.snapshot_digest(setup[:card_store])

    # Every completed attempt had a matching :started write-ahead record
    for att <- diag.attempts do
      idx = att.attempt_index
      assert_receive {:attempt, %{attempt_index: ^idx, outcome: :started}}
      assert_receive {:attempt, ^att}
    end

    # Every decision beat carries attempted_action == applied_action and substituted?: false
    dec_beats = Enum.filter(replay.beats, &(&1.decision != nil))
    assert dec_beats != []

    for b <- dec_beats do
      assert b.decision.substituted? == false
      assert b.decision.recovery == nil
      assert Map.has_key?(b.decision, :attempted_action)
      assert Map.has_key?(b.decision, :applied_action)
    end

    # Reproducer v4 round-trips string seats ("seat1"/"seat2") and store digest cleanly!
    etf =
      Reproducer.save_bundle(dir, diag.decks, diag, %{
        card_store_digest: diag.card_store_digest,
        discovery_source: :game_first
      })

    assert {:clean, _steps} = Reproducer.verify_bundle(etf, setup[:card_store])
  end

  @tag :tmp_dir
  test "rejected prompt answer and rejected priority action record failure-before-recovery, distinguish attempted vs applied, and round-trip through Replay",
       %{tmp_dir: dir} do
    {a, b, setup} = Demo.setup()

    # Build a local scorer that exercises Determinize.sample cleanly and lets normal play run
    det_checked = :ets.new(:det_checked, [:set, :public])

    local_scorer = fn req ->
      if req.kind == :priority and is_function(req.determinize_fn, 1) do
        s1 = req.determinize_fn.(777)
        s2 = req.determinize_fn.(778)

        if s1 != nil and s2 != nil do
          same_view? =
            Preme.Projection.for_player(s1, req.proj.viewer_id) ==
              Preme.Projection.for_player(s2, req.proj.viewer_id)

          :ets.insert(det_checked, {:checked, same_view?})
        end
      end

      [{k, q}] = Map.to_list(req.questions)

      case q["type"] do
        "choice" ->
          [first_k | _] = Map.keys(q["criteria"]) |> Enum.sort()

          probs =
            Map.new(q["criteria"], fn {id, _} -> {id, if(id == first_k, do: 1.0, else: 0.0)} end)

          {:ok, %{k => %{"probabilities" => probs}}}

        "noul" ->
          {:ok, %{k => %{"noul" => 1.0}}}
      end
    end

    opts =
      [
        seed: 43,
        seat1_backend: :local,
        seat1_client_opts: [local_scorer: local_scorer],
        seat2_backend: :heuristic
      ] ++ setup

    assert {:ok, replay, diag} = PremeAgents.record_with_diagnostics(a, b, opts)
    assert diag.status == :finished
    assert [{:checked, true}] = :ets.lookup(det_checked, :checked)

    # Lossless Replay save/load preserves all new execution fields
    path = Path.join(dir, "local.json.gz")
    assert {:ok, _} = Replay.save!(replay, path)
    assert {:ok, loaded} = Replay.load(path)
    assert Map.delete(loaded, :file_size_bytes) == replay
  end

  @tag :tmp_dir
  test "forced invalid prompt answer and forced invalid priority action record exact rejection reasons, recovery path, and Reproducer bundle",
       %{tmp_dir: dir} do
    {a, b, setup} = Demo.setup()
    # Inject exactly one invalid prompt answer (on the first :mulligan_decision) and
    # exactly one invalid priority action (on the first priority decision), letting
    # Recorder recover and finish the game cleanly!
    flags = :ets.new(:inject_flags, [:set, :public])

    override = fn
      :prompt, _pid, %{kind: :mulligan_decision}, proposed ->
        if :ets.insert_new(flags, {:prompt_done, true}),
          do: :bogus_mulligan_answer,
          else: proposed

      :priority, _pid, _legal, proposed ->
        if :ets.insert_new(flags, {:priority_done, true}),
          do: {:play_land, 999_999},
          else: proposed

      _, _, _, proposed ->
        proposed
    end

    opts = [seed: 43, decision_override: override] ++ setup
    assert {:ok, replay, diag} = PremeAgents.record_with_diagnostics(a, b, opts)
    assert diag.status == :finished
    assert diag.substitutions >= 2

    # 1. Verify rejected prompt beat recorded failure BEFORE recovery and distinguished attempted vs applied
    prompt_sub =
      Enum.find(replay.beats, fn b ->
        b.decision && b.decision[:recovery] && b.decision.recovery.path == :prompt_fallback
      end)

    assert prompt_sub != nil
    assert prompt_sub.decision.substituted? == true
    assert match?({:respond, _, :bogus_mulligan_answer}, prompt_sub.decision.attempted_action)
    assert prompt_sub.decision.applied_action != prompt_sub.decision.attempted_action
    assert prompt_sub.decision.recovery.reason != nil
    assert length(prompt_sub.decision.recovery.rejections) >= 1
    assert {prompt_sub.decision.player_id, prompt_sub.decision.applied_action} in diag.action_log

    # 2. Verify rejected priority beat recorded failure BEFORE recovery and applied :pass_priority
    prio_sub =
      Enum.find(replay.beats, fn b ->
        b.decision && b.decision[:recovery] && b.decision.recovery.path == :priority_pass_fallback
      end)

    assert prio_sub != nil
    assert prio_sub.decision.substituted? == true
    assert prio_sub.decision.attempted_action == {:play_land, 999_999}
    assert prio_sub.decision.applied_action == :pass_priority
    assert prio_sub.decision.recovery.reason != nil
    assert length(prio_sub.decision.recovery.rejections) == 1
    assert {prio_sub.decision.player_id, :pass_priority} in diag.action_log

    # 3. Verify attempts list captured rejected attempts BEFORE their recovery attempts with recovery_of links
    rejected_prompt_att =
      Enum.find(
        diag.attempts,
        &match?(%{action: {:respond, _, :bogus_mulligan_answer}, outcome: {:error, _}}, &1)
      )

    recovered_prompt_att =
      Enum.find(diag.attempts, &(&1.recovery_of == rejected_prompt_att.attempt_index))

    assert rejected_prompt_att != nil
    assert recovered_prompt_att != nil
    assert recovered_prompt_att.source == :fallback
    assert recovered_prompt_att.outcome == :ok
    assert recovered_prompt_att.step_before == rejected_prompt_att.step_after

    rejected_prio_att =
      Enum.find(
        diag.attempts,
        &match?(%{action: {:play_land, 999_999}, outcome: {:error, _}}, &1)
      )

    recovered_prio_att =
      Enum.find(diag.attempts, &(&1.recovery_of == rejected_prio_att.attempt_index))

    assert rejected_prio_att != nil
    assert recovered_prio_att != nil
    assert recovered_prio_att.action == :pass_priority
    assert recovered_prio_att.source == :fallback
    assert recovered_prio_att.outcome == :ok

    # 4. Replay codec round-trip AND deterministic zero-API Reproducer v4 verification both pass!
    replay_path = Path.join(dir, "forced_recovery.json.gz")
    assert {:ok, _} = Replay.save!(replay, replay_path)
    assert {:ok, loaded} = Replay.load(replay_path)
    assert Map.delete(loaded, :file_size_bytes) == replay

    etf =
      Reproducer.save_bundle(dir, diag.decks, diag, %{
        card_store_digest: diag.card_store_digest
      })

    assert {:clean, _steps} = Reproducer.verify_bundle(etf, setup[:card_store])
  end
end
