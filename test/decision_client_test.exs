defmodule PremeAgents.DecisionClientTest do
  use ExUnit.Case, async: true

  defp one_hot(criteria, choice),
    do: Map.new(criteria, fn {k, _} -> {k, if(k == choice, do: 1.0, else: 0.0)} end)

  alias PremeAgents.DecisionClient

  defp sample_proj(viewer \\ "seat1") do
    %{
      viewer_id: viewer,
      status: :in_progress,
      turn_number: 2,
      turn_order: ["seat1", "seat2"],
      active_player_id: viewer,
      priority_player_id: viewer,
      phase: :precombat_main,
      step: :precombat_main,
      combat: nil,
      battlefield: [
        %{
          object_id: 10,
          name: "Mountain",
          controller_id: "seat1",
          owner_id: "seat1",
          zone: :battlefield,
          types: [:land],
          subtypes: ["Mountain"],
          supertypes: [:basic],
          mana_cost: nil,
          power: nil,
          toughness: nil,
          loyalty: nil,
          defense: nil,
          counters: %{},
          damage_marked: 0,
          keywords: [],
          abilities: [],
          attached_to: nil,
          summoning_sick?: false,
          tapped?: false
        },
        %{
          object_id: 20,
          name: "Monastery Swiftspear",
          controller_id: "seat1",
          owner_id: "seat1",
          zone: :battlefield,
          types: [:creature],
          subtypes: ["Human", "Monk"],
          supertypes: [],
          mana_cost: %{R: 1},
          power: 1,
          toughness: 2,
          loyalty: nil,
          defense: nil,
          counters: %{},
          damage_marked: 0,
          keywords: [:haste, :prowess],
          abilities: [],
          attached_to: nil,
          summoning_sick?: false,
          tapped?: false
        }
      ],
      stack: [],
      exile: [],
      command: [],
      players: %{
        "seat1" => %{
          id: "seat1",
          name: "Jev",
          life: 20,
          counters: %{},
          mana_pool: %{},
          emblems: [],
          hand: [
            %{
              object_id: 11,
              name: "Mountain",
              zone: :hand,
              types: [:land],
              subtypes: ["Mountain"],
              supertypes: [:basic],
              mana_cost: nil,
              power: nil,
              toughness: nil,
              loyalty: nil,
              defense: nil,
              counters: %{},
              damage_marked: 0,
              keywords: [],
              abilities: [],
              attached_to: nil,
              summoning_sick?: false,
              tapped?: false
            },
            %{
              object_id: 12,
              name: "Shock",
              zone: :hand,
              types: [:instant],
              subtypes: [],
              supertypes: [],
              mana_cost: %{R: 1},
              power: nil,
              toughness: nil,
              loyalty: nil,
              defense: nil,
              counters: %{},
              damage_marked: 0,
              keywords: [],
              abilities: [],
              attached_to: nil,
              summoning_sick?: false,
              tapped?: false
            }
          ],
          library: %{count: 50, top: nil},
          graveyard: []
        },
        "seat2" => %{
          id: "seat2",
          name: "Gemini Decision",
          life: 18,
          counters: %{},
          mana_pool: %{},
          emblems: [],
          hand: %{count: 6},
          library: %{count: 51, top: nil},
          graveyard: []
        }
      },
      pending_prompt: nil
    }
  end

  test "Jev client formats systemone request and returns calibrated probability trace" do
    test_pid = self()

    http_fun = fn endpoint, headers, body ->
      decoded = JSON.decode!(body)
      send(test_pid, {:jev_req, endpoint, headers, decoded})

      criteria = get_in(decoded, ["questions", "action", "criteria"])
      # Pick the key whose description mentions Mountain
      {land_key, _} = Enum.find(criteria, fn {_k, desc} -> String.contains?(desc, "Mountain") end)
      other_keys = Map.keys(criteria) -- [land_key]

      probs =
        Map.put(
          Map.new(other_keys, fn k -> {k, Float.round(0.22 / max(length(other_keys), 1), 4)} end),
          land_key,
          0.78
        )

      resp =
        JSON.encode!(%{
          "answers" => %{
            "action" => %{"choice" => land_key, "probabilities" => probs}
          },
          "usage" => %{"total_input_tokens" => 410}
        })

      {:ok, {200, [], resp}}
    end

    ctx =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "test-jev-key",
        model: "jev-latest",
        player_name: "Jev",
        deck_name: "Mono-Red Aggro",
        temperature: 0.0,
        http_fun: http_fun
      )

    legal = [:pass_priority, {:play_land, 11}, {:cast_spell, 12, %{}}]
    {action, trace, next_ctx} = DecisionClient.choose_action(sample_proj(), legal, [], ctx)

    assert action == {:play_land, 11}
    assert next_ctx.stats.api_calls == 1
    assert next_ctx.stats.input_tokens == 410

    assert_received {:jev_req, ~c"https://api.typesafe.ai/v1/systemone", headers, payload}
    assert payload["model"] == "jev-latest"
    assert is_binary(payload["state"])

    assert Enum.any?(headers, fn {k, v} ->
             k == ~c"authorization" and v == ~c"Bearer test-jev-key"
           end)

    assert trace.backend == :jev
    assert trace.player_name == "Jev"
    assert trace.headline == "Play Mountain"
    assert trace.metric == :probability
    assert trace.fallback? == false

    chosen_opt = Enum.find(trace.options, & &1.chosen?)
    assert chosen_opt.label == "Play Mountain"
    choices = payload["questions"]["action"]["criteria"]
    assert Map.keys(trace.choice_probabilities) |> Enum.sort() == Enum.sort(Map.keys(choices))
    assert choices[trace.chosen_key] =~ "Mountain"
    assert trace.choice_probabilities[trace.chosen_key] == chosen_opt.prob
    encoded = PremeAgents.Replay.Codec.encode_gzip!(trace)
    assert {:ok, ^trace} = PremeAgents.Replay.Codec.decode_gzip(encoded)
    assert_in_delta chosen_opt.prob, 0.78, 0.001
  end

  test "Gemini Decision client formats decisions request for mulligan noul and batched attackers" do
    test_pid = self()

    http_fun = fn endpoint, headers, body ->
      decoded = JSON.decode!(body)
      send(test_pid, {:gemini_req, endpoint, headers, decoded})

      answers =
        Map.new(decoded["questions"], fn
          {"keep_hand", _} ->
            {"keep_hand", %{"noul" => 0.87}}

          {"attackers", %{"criteria" => criteria}} ->
            {atk_key, _} =
              Enum.find(criteria, fn {_k, desc} -> String.starts_with?(desc, "Attack") end)

            {hold_key, _} = Enum.find(criteria, fn {k, _} -> k != atk_key end)

            {"attackers",
             %{"choice" => atk_key, "probabilities" => %{atk_key => 0.91, hold_key => 0.09}}}
        end)

      resp = JSON.encode!(%{"answers" => answers, "usage" => %{"input_tokens" => 320}})
      {:ok, {200, [], resp}}
    end

    ctx =
      DecisionClient.new_ctx(
        backend: :gemini,
        api_key: "test-gemini-key",
        model: "gemini-decision-2",
        player_name: "Gemini Decision",
        deck_name: "Mono-Blue Tempo",
        temperature: 0.0,
        http_fun: http_fun
      )

    mull_prompt = %{
      kind: :mulligan_decision,
      message: "Keep or mulligan?",
      options: %{mulligan_count: 0}
    }

    {mull_ans, mull_trace, ctx} =
      DecisionClient.answer_prompt(sample_proj(), mull_prompt, [], ctx)

    assert mull_ans == :keep
    assert mull_trace.metric == :yes_no
    assert mull_trace.headline == "Keep (7 cards)"
    assert Enum.any?(mull_trace.options, &(&1.chosen? and abs(&1.prob - 0.87) < 0.001))

    assert_received {:gemini_req, ~c"https://generativelanguage.googleapis.com/v1beta/decisions",
                     headers, payload}

    assert payload["model"] == "gemini-decision-2"
    assert is_binary(payload["input"])

    assert Enum.any?(headers, fn {k, v} ->
             k == ~c"x-goog-api-key" and v == ~c"test-gemini-key"
           end)

    atk_prompt = %{
      kind: :declare_attackers,
      message: "Declare attackers",
      options: %{candidates: [20], valid_targets: [{:player, "seat2"}]}
    }

    {atk_ans, atk_trace, _ctx} = DecisionClient.answer_prompt(sample_proj(), atk_prompt, [], ctx)
    assert atk_ans == %{20 => {:player, "seat2"}}
    assert atk_trace.kind == :attackers
    assert atk_trace.headline =~ "Monastery Swiftspear"
    chosen = Enum.find(atk_trace.options, & &1.chosen?)
    assert chosen.label =~ "Attack"
    assert_in_delta chosen.prob, 0.91, 0.001
  end

  test "falls back cleanly to heuristic and flags trace on HTTP error" do
    http_fun = fn _endpoint, _headers, _body ->
      {:ok, {401, [], ~s({"error":"bad key"})}}
    end

    ctx =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "bad",
        http_fun: http_fun
      )

    legal = [:pass_priority, {:play_land, 11}]
    {action, trace, next_ctx} = DecisionClient.choose_action(sample_proj(), legal, [], ctx)

    assert action in legal
    assert trace.fallback? == true
    assert next_ctx.stats.api_errors == 1
    assert next_ctx.stats.fallbacks == 1
  end

  test "falls back to phase when projection step is nil during main phases" do
    proj = %{sample_proj() | phase: :precombat_main, step: nil}
    ctx = DecisionClient.new_ctx(backend: :heuristic, player_name: "Heuristic A")

    {_action, trace, _next_ctx} =
      DecisionClient.choose_action(proj, [:pass_priority, {:play_land, 11}], [], ctx)

    assert trace.step == :precombat_main
    assert trace.phase == :precombat_main
  end

  test "defaults to strict argmax (temperature 0.0) over calibrated probabilities" do
    http_fun = fn _endpoint, _headers, body ->
      payload = JSON.decode!(body)
      criteria = get_in(payload, ["questions", "action", "criteria"])
      {best_key, _} = Enum.find(criteria, fn {_k, desc} -> String.contains?(desc, "Mountain") end)
      {other_key, _} = Enum.find(criteria, fn {k, _} -> k != best_key end)

      resp = %{
        "answers" => %{
          "action" => %{
            "choice" => other_key,
            "probabilities" => %{best_key => 0.39, other_key => 0.32}
          }
        },
        "usage" => %{"total_input_tokens" => 500}
      }

      {:ok, {200, [], JSON.encode!(resp)}}
    end

    ctx = DecisionClient.new_ctx(backend: :jev, api_key: "test-key", http_fun: http_fun)
    assert ctx.temperature == 0.0

    legal = [:pass_priority, {:play_land, 11}]
    {action, trace, _next_ctx} = DecisionClient.choose_action(sample_proj(), legal, [], ctx)

    assert action == {:play_land, 11}
    assert trace.sampled_non_top? == false
  end

  test "cycling can pay X for Soldiers or decline" do
    for {choice, expected} <- [{"Pay X = 2", {:auto_pay_x, 2, :auto}}, {"Decline payment", false}] do
      http = fn _, _, body ->
        criteria = JSON.decode!(body)["questions"]["optional_x"]["criteria"]
        {key, _} = Enum.find(criteria, fn {_, label} -> label == choice end)
        response = %{"choice" => key, "probabilities" => one_hot(criteria, key)}
        {:ok, {200, [], JSON.encode!(%{"answers" => %{"optional_x" => response}})}}
      end

      ctx =
        DecisionClient.new_ctx(
          backend: :gemini,
          api_key: "test",
          model: "test",
          player_name: "Gemini",
          deck_name: "UW",
          temperature: 0.0,
          http_fun: http
        )

      prompt = %{kind: :pay_optional_cost, options: %{has_x?: true}, message: "Pay X?"}
      proj = put_in(sample_proj(), [:players, "seat1", :mana_pool], %{W: 2})

      assert {^expected, %{fallback?: false}, _} =
               DecisionClient.answer_prompt(proj, prompt, [], ctx)
    end
  end

  test "captures exact wire prompt_requests for Jev (state) and Gemini (input)" do
    for {backend, expected_field, expected_model} <- [
          {:jev, "state", "jev-latest"},
          {:gemini, "input", "gemini-decision-2"}
        ] do
      http = fn _url, _headers, body ->
        decoded = JSON.decode!(body)
        assert Map.has_key?(decoded, expected_field)
        criteria = decoded["questions"]["action"]["criteria"]
        {first_key, _} = Enum.min_by(criteria, &elem(&1, 0))

        resp = %{
          "answers" => %{
            "action" => %{"choice" => first_key, "probabilities" => one_hot(criteria, first_key)}
          }
        }

        {:ok, {200, [], JSON.encode!(resp)}}
      end

      ctx =
        DecisionClient.new_ctx(
          backend: backend,
          api_key: "test",
          temperature: 0.0,
          http_fun: http
        )

      {_action, trace, _next} =
        DecisionClient.choose_action(sample_proj(), [:pass_priority, {:play_land, 11}], [], ctx)

      assert [req] = trace.prompt_requests
      assert req.field == expected_field
      assert req.model == expected_model
      assert req.observation =~ "GAME STATE | You: seat1"
      assert Map.has_key?(req.questions, "action")
    end
  end

  defp reply_ctx(fun, mode) do
    http = fn _, _, body ->
      answers = fun.(JSON.decode!(body)["questions"])
      {:ok, {200, [], JSON.encode!(%{"answers" => answers})}}
    end

    DecisionClient.new_ctx(
      backend: :jev,
      api_key: "stub",
      http_fun: http,
      shared_choice_mode: mode
    )
  end

  defp assert_provider_failure({_, trace, ctx}) do
    assert trace.fallback?
    assert trace.fallback_reason =~ "invalid_answer"
    assert ctx.stats.api_errors == 1
    assert ctx.stats.fallbacks == 1
  end

  test "HTTP 200 with a missing, null or malformed yes/no is a recorded provider failure" do
    prompt = %{id: 1, kind: :confirm_may, message: "Sacrifice all?", options: %{}}

    for reply <- [
          nil,
          %{},
          %{"may" => nil},
          %{"may" => %{"noul" => nil}},
          %{"may" => %{"noul" => "yes"}}
        ] do
      ctx = reply_ctx(fn _ -> reply end, :single)
      assert_provider_failure(DecisionClient.answer_prompt(sample_proj(), prompt, [], ctx))
    end
  end

  test "incomplete HTTP 200 batches fail as a whole across choice, score and factored modes" do
    for mode <- [:single, :debias, :factored, :score_only, :score_ensemble] do
      ctx =
        reply_ctx(
          fn qs ->
            {missing, _} = Enum.max_by(qs, fn {k, _} -> k end)

            Map.new(Map.delete(qs, missing), fn {key, q} ->
              answer =
                case q["type"] do
                  "noul" ->
                    %{"noul" => 0.3}

                  "score" ->
                    %{"score" => 3}

                  "choice" ->
                    %{"probabilities" => one_hot(q["criteria"], hd(Map.keys(q["criteria"])))}
                end

              {key, answer}
            end)
          end,
          mode
        )

      assert_provider_failure(
        DecisionClient.choose_action(
          sample_proj(),
          [:pass_priority, {:play_land, 11}, {:cast_spell, 12, %{}}],
          [],
          ctx
        )
      )
    end
  end

  test "null, missing and malformed probabilities cannot outrank a valid option" do
    for value <- [nil, "0.2", -1, 2, :missing] do
      ctx =
        reply_ctx(
          fn qs ->
            [a, b] = Map.keys(qs["action"]["criteria"])
            ps = if value == :missing, do: %{a => 0.9}, else: %{a => 0.9, b => value}
            %{"action" => %{"probabilities" => ps}}
          end,
          :single
        )

      assert_provider_failure(
        DecisionClient.choose_action(sample_proj(), [:pass_priority, {:play_land, 11}], [], ctx)
      )
    end
  end

  test "a scorer exception, exit, throw or invalid return is recorded and the match continues" do
    {a, b, opts} = PremeAgents.Demo.setup()

    for {scorer, reason} <- [
          {fn _ -> raise "boom" end, "boom"},
          {fn _ -> exit(:timeout) end, "scorer_exit"},
          {fn _ -> throw(:x) end, "scorer_throw"},
          {fn _ -> {:ok, nil} end, "invalid_scorer_reply"}
        ] do
      {:ok, r} =
        PremeAgents.record(
          a,
          b,
          [seed: 43, seat1_backend: :local, seat1_client_opts: [local_scorer: scorer]] ++ opts
        )

      assert r.result.ended_reason == "normal"

      assert Enum.any?(r.beats, fn beat ->
               d = beat.decision
               d && d.fallback? && d.fallback_reason =~ reason
             end)

      assert r.result.seat_stats["seat1"].api_errors > 0
      assert r.result.seat_stats["seat1"].fallbacks > 0
    end
  end

  test "partition records per-card yes probabilities" do
    proj = sample_proj()
    [card | _] = proj.players["seat1"].hand
    cards = for id <- 101..106, do: %{card | object_id: id, name: "Card #{id}"}
    ctx = reply_ctx(fn qs -> Map.new(qs, fn {k, _} -> {k, %{"noul" => 0.9}} end) end, :single)
    prompt = %{id: 1, kind: :scry, message: "Scry 6", options: %{cards: cards}}
    {_, trace, _} = DecisionClient.answer_prompt(proj, prompt, [], ctx)
    assert length(trace.sub_decisions) == 6

    for sub <- trace.sub_decisions do
      assert sub.yes_answer
      assert_in_delta sub.yes_prob, 0.9, 0.0001
    end
  end

  test "a partial partition reply does not decide the remaining cards" do
    proj = sample_proj()
    [card | _] = proj.players["seat1"].hand
    cards = for id <- 101..106, do: %{card | object_id: id, name: "Card #{id}"}

    ctx =
      reply_ctx(
        fn qs ->
          assert map_size(qs) == length(cards)
          assert Enum.all?(qs, fn {_, q} -> q["type"] == "noul" end)
          %{"c_101" => %{"noul" => 0.9}}
        end,
        :single
      )

    prompt = %{id: 1, kind: :scry, message: "Scry 6", options: %{cards: cards}}
    assert_provider_failure(DecisionClient.answer_prompt(proj, prompt, [], ctx))
  end

  test "a malformed score fails the batch before ranking" do
    for score <- [nil, "3", -1, 5] do
      ctx =
        reply_ctx(
          fn qs ->
            Map.new(qs, fn {k, q} ->
              assert q["type"] == "score"
              {k, %{"score" => score}}
            end)
          end,
          :score_only
        )

      assert_provider_failure(
        DecisionClient.choose_action(sample_proj(), [:pass_priority, {:play_land, 11}], [], ctx)
      )
    end
  end

  defp multi_q_ctx(bad_indices) do
    counter = :atomics.new(1, [])

    scorer = fn req ->
      idx = :atomics.add_get(counter, 1, 1) - 1

      answers =
        Map.new(req.questions, fn {k, q} ->
          ans =
            if idx in bad_indices do
              nil
            else
              case q["type"] do
                "choice" ->
                  ks = Map.keys(q["criteria"]) |> Enum.sort()
                  n = length(ks)
                  probs = Map.new(ks, &{&1, Float.round(1.0 / n, 4)})
                  %{"choice" => hd(ks), "probabilities" => probs}

                "noul" ->
                  %{"noul" => 0.9}

                "score" ->
                  %{"score" => 2}
              end
            end

          {k, ans}
        end)

      {:ok, answers}
    end

    DecisionClient.new_ctx(backend: :local, local_scorer: scorer)
  end

  defp multi_q_proj do
    bf = fn attrs ->
      Map.merge(
        %{
          zone: :battlefield,
          controller_id: "seat1",
          owner_id: "seat1",
          types: [:creature],
          supertypes: [],
          subtypes: [],
          keywords: [],
          abilities: [],
          power: 4,
          toughness: 4,
          tapped?: false,
          summoning_sick?: false,
          damage_marked: 0,
          counters: %{},
          attached_to: nil,
          mana_cost: nil,
          colors: []
        },
        attrs
      )
    end

    objs = [
      bf.(%{object_id: 1, name: "A1"}),
      bf.(%{object_id: 2, name: "A2"}),
      bf.(%{
        object_id: 3,
        name: "B3",
        controller_id: "seat2",
        owner_id: "seat2",
        power: 2,
        toughness: 2
      }),
      bf.(%{
        object_id: 4,
        name: "B4",
        controller_id: "seat2",
        owner_id: "seat2",
        power: 2,
        toughness: 2
      }),
      bf.(%{
        object_id: 5,
        name: "B5",
        controller_id: "seat2",
        owner_id: "seat2",
        power: 2,
        toughness: 2
      }),
      bf.(%{
        object_id: 6,
        name: "B6",
        controller_id: "seat2",
        owner_id: "seat2",
        power: 2,
        toughness: 2
      }),
      bf.(%{
        object_id: 7,
        name: "Forest",
        types: [:land],
        subtypes: ["Forest"],
        power: nil,
        toughness: nil
      }),
      bf.(%{
        object_id: 8,
        name: "Mountain",
        types: [:land],
        subtypes: ["Mountain"],
        power: nil,
        toughness: nil
      })
    ]

    %{sample_proj() | phase: :combat, step: :combat_damage, battlefield: objs}
  end

  test "assign_combat_damage records every attacker's probabilities and flags earlier fallbacks" do
    proj = multi_q_proj()

    spec = fn bs ->
      %{
        power: 5,
        blockers: bs,
        trample?: false,
        attack_target: nil,
        lethal: Map.new(bs, &{&1, 2})
      }
    end

    prompt = %{
      id: 1,
      kind: :assign_combat_damage,
      message: "Assign combat damage",
      options: %{attackers: %{1 => spec.([3, 4]), 2 => spec.([5, 6])}}
    }

    {_ans, trace, ctx} = DecisionClient.answer_prompt(proj, prompt, [], multi_q_ctx([]))
    assert trace.fallback? == false
    assert trace.fallback_reason == nil
    assert ctx.stats.fallbacks == 0
    assert length(trace.sub_decisions) == 2
    assert length(trace.prompt_requests) == 2

    for {sub, pr} <- Enum.zip(trace.sub_decisions, trace.prompt_requests) do
      [{_qkey, q}] = Map.to_list(pr.questions)
      assert sub.fallback? == false
      assert length(sub.options) == map_size(q["criteria"])
      assert Enum.sort(Map.keys(sub.choice_probabilities)) == Enum.sort(Map.keys(q["criteria"]))
      assert Map.has_key?(sub.choice_probabilities, sub.chosen_key)
    end

    encoded = PremeAgents.Replay.Codec.encode_gzip!(trace)
    assert {:ok, ^trace} = PremeAgents.Replay.Codec.decode_gzip(encoded)

    {_ans0, trace0, ctx0} = DecisionClient.answer_prompt(proj, prompt, [], multi_q_ctx([0]))
    assert trace0.fallback? == true
    assert trace0.fallback_reason =~ "dmg_1"
    assert ctx0.stats.fallbacks == 1
    assert [sub_bad, sub_ok] = trace0.sub_decisions
    assert sub_bad.fallback? == true
    assert sub_ok.fallback? == false
    assert length(sub_ok.options) == 2
    assert length(trace0.prompt_requests) == 2

    assert Enum.map(trace0.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "dmg_1",
             "dmg_2"
           ]

    {_ans1, trace1, ctx1} = DecisionClient.answer_prompt(proj, prompt, [], multi_q_ctx([1]))
    assert trace1.fallback? == true
    assert trace1.fallback_reason =~ "dmg_2"
    assert ctx1.stats.fallbacks == 1
    assert [sub_ok2, sub_bad2] = trace1.sub_decisions
    assert sub_ok2.fallback? == false
    assert length(sub_ok2.options) == 2
    assert sub_bad2.fallback? == true
    assert length(trace1.prompt_requests) == 2

    assert Enum.map(trace1.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "dmg_1",
             "dmg_2"
           ]
  end

  test "choose_keep_per_type records every type's probabilities and flags earlier fallbacks" do
    proj = multi_q_proj()

    prompt = %{
      id: 1,
      kind: :choose_keep_per_type,
      message: "Cataclysm",
      options: %{types: [:creature, :land], candidates_by_type: %{creature: [1, 2], land: [7, 8]}}
    }

    {_ans, trace, ctx} = DecisionClient.answer_prompt(proj, prompt, [], multi_q_ctx([]))
    assert trace.fallback? == false
    assert ctx.stats.fallbacks == 0
    assert length(trace.sub_decisions) == 2
    assert length(trace.prompt_requests) == 2

    for sub <- trace.sub_decisions do
      assert sub.fallback? == false
      assert length(sub.options) == 2
      assert map_size(sub.choice_probabilities) == 2
    end

    {_ans0, trace0, ctx0} = DecisionClient.answer_prompt(proj, prompt, [], multi_q_ctx([0]))
    assert trace0.fallback? == true
    assert trace0.fallback_reason =~ "keep_creature"
    assert ctx0.stats.fallbacks == 1
    assert [%{fallback?: true}, %{fallback?: false, options: [_, _]}] = trace0.sub_decisions

    {_ans1, trace1, ctx1} = DecisionClient.answer_prompt(proj, prompt, [], multi_q_ctx([1]))
    assert trace1.fallback? == true
    assert trace1.fallback_reason =~ "keep_land"
    assert ctx1.stats.fallbacks == 1
    assert [%{fallback?: false, options: [_, _]}, %{fallback?: true}] = trace1.sub_decisions
  end

  test "optional discard and optional sacrifice record yes/no and pick traces including single-card hands" do
    proj = multi_q_proj()
    hand = proj.players["seat1"].hand
    [one_card | _] = hand

    od_one = %{
      id: 1,
      kind: :discard,
      message: "Discard a card?",
      options: %{
        candidates: [one_card.object_id],
        cards: [one_card],
        hand: [one_card],
        count: 1,
        optional?: true
      }
    }

    {ans_one, trace_one, ctx_one} =
      DecisionClient.answer_prompt(proj, od_one, [], multi_q_ctx([]))

    assert ans_one == [one_card.object_id]
    assert trace_one != nil
    assert trace_one.kind == :discard
    assert trace_one.fallback? == false
    assert ctx_one.stats.fallbacks == 0
    assert length(trace_one.options) == 2
    assert length(trace_one.prompt_requests) == 1

    od_two = %{
      id: 2,
      kind: :discard,
      message: "Discard a card?",
      options: %{
        candidates: Enum.map(hand, & &1.object_id),
        cards: hand,
        hand: hand,
        count: 1,
        optional?: true
      }
    }

    {ans_two, trace_two, _} = DecisionClient.answer_prompt(proj, od_two, [], multi_q_ctx([]))
    assert length(ans_two) == 1
    assert trace_two.fallback? == false
    assert length(trace_two.sub_decisions) == 2
    assert length(trace_two.prompt_requests) == 2

    {_ans_fail2, trace_fail2, ctx_fail2} =
      DecisionClient.answer_prompt(proj, od_two, [], multi_q_ctx([1]))

    assert trace_fail2.fallback? == true
    assert trace_fail2.fallback_reason =~ "discard"
    assert ctx_fail2.stats.fallbacks == 1
    assert [%{fallback?: false, options: [_, _]}, %{fallback?: true}] = trace_fail2.sub_decisions
    assert length(trace_fail2.prompt_requests) == 2

    assert Enum.map(trace_fail2.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "opt_discard",
             "discard"
           ]

    # Optional sacrifice/cost objects with 1 candidate and with 2 candidates (including earlier fallback)
    opt_sac_one = %{
      id: 3,
      kind: :sacrifice_objects,
      message: "Sacrifice a creature?",
      options: %{candidates: [1], count: 1, optional?: true, cost_kind: :sacrifice}
    }

    {sac_ans1, sac_trace1, _} =
      DecisionClient.answer_prompt(proj, opt_sac_one, [], multi_q_ctx([]))

    assert sac_ans1 == [1]
    assert sac_trace1 != nil
    assert sac_trace1.fallback? == false
    assert length(sac_trace1.options) == 2
    assert length(sac_trace1.prompt_requests) == 1

    opt_sac_two = %{
      id: 4,
      kind: :sacrifice_objects,
      message: "Sacrifice a creature?",
      options: %{candidates: [1, 2], count: 1, optional?: true, cost_kind: :sacrifice}
    }

    {_sac_ans2, sac_trace2, _} =
      DecisionClient.answer_prompt(proj, opt_sac_two, [], multi_q_ctx([]))

    assert sac_trace2.fallback? == false
    assert length(sac_trace2.sub_decisions) == 2
    assert length(sac_trace2.prompt_requests) == 2

    # Heuristic returns a non-empty list for sacrifice_objects, so bad=[0] exercises step 1 fallback + step 2 model call.
    {_sac_ans_bad0, sac_trace_bad0, sac_ctx_bad0} =
      DecisionClient.answer_prompt(proj, opt_sac_two, [], multi_q_ctx([0]))

    assert sac_trace_bad0.fallback? == true
    assert sac_trace_bad0.fallback_reason =~ "opt_sac"
    assert sac_ctx_bad0.stats.fallbacks == 1
  end

  test "a failed second order-reversal debias call falls back and records the error" do
    for second_reply <- [
          {:ok, {401, [], ~s({"error":"second call failed"})}},
          {:ok, {200, [], JSON.encode!(%{"answers" => %{"action" => nil}})}}
        ] do
      counter = :atomics.new(1, [])

      http_fun = fn _endpoint, _headers, body ->
        call_n = :atomics.add_get(counter, 1, 1)

        if call_n == 1 do
          criteria = JSON.decode!(body)["questions"]["action"]["criteria"]
          [k1, k2] = Map.keys(criteria) |> Enum.sort()

          resp =
            JSON.encode!(%{
              "answers" => %{
                "action" => %{"choice" => k1, "probabilities" => %{k1 => 0.52, k2 => 0.48}}
              }
            })

          {:ok, {200, [], resp}}
        else
          second_reply
        end
      end

      ctx =
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "stub",
          http_fun: http_fun,
          debias_margin: 0.20
        )

      {action, trace, next_ctx} =
        DecisionClient.choose_action(sample_proj(), [:pass_priority, {:play_land, 11}], [], ctx)

      assert :atomics.get(counter, 1) == 2
      assert action in [:pass_priority, {:play_land, 11}]
      assert trace.fallback? == true
      assert trace.fallback_reason != nil
      assert next_ctx.stats.api_errors == 1
      assert next_ctx.stats.fallbacks == 1
    end
  end

  test "choose_targets offers both identical creatures when one is targeted on the stack" do
    proj = sample_proj()
    [_, creature] = proj.battlefield
    g1 = %{creature | object_id: 21, name: "Goblin", power: 2, toughness: 2, keywords: []}
    g2 = %{g1 | object_id: 22}

    shock = %{
      object_id: 50,
      name: "Shock",
      zone: :stack,
      controller_id: "seat2",
      stack_info: %{
        kind: :spell,
        targets: [%{kind: :object, object_id: 22, name: "Goblin", hidden?: false}]
      }
    }

    proj_stack = %{proj | battlefield: [g1, g2], stack: [shock]}

    prompt = %{
      id: 1,
      kind: :choose_targets,
      message: "Choose target creature for Giant Growth",
      options: %{
        legal_targets: [{:object, 21}, {:object, 22}],
        min_targets: 1,
        max_targets: 1,
        description: "Target creature gets +3/+3 until end of turn."
      }
    }

    test_pid = self()

    scorer = fn req ->
      send(test_pid, {:target_req, req})
      %{"target" => %{"criteria" => crit}} = req.questions
      {pick_key, _} = Enum.find(crit, fn {_k, desc} -> desc =~ "#22" end)
      {:ok, %{"target" => %{"choice" => pick_key, "probabilities" => one_hot(crit, pick_key)}}}
    end

    ctx = DecisionClient.new_ctx(backend: :local, local_scorer: scorer)
    {ans, trace, _ctx} = DecisionClient.answer_prompt(proj_stack, prompt, [], ctx)

    assert ans == [{:object, 22}]
    assert trace != nil
    assert trace.fallback? == false
    assert length(trace.options) == 2
    assert_received {:target_req, req}
    assert map_size(req.questions["target"]["criteria"]) == 2
  end

  test "sequential prompts keep answered steps and prompts when a later step fails" do
    proj = multi_q_proj()

    hand =
      for i <- 11..14 do
        %{
          object_id: i,
          name: "Card #{i}",
          zone: {:hand, "seat1"},
          types: [:creature],
          subtypes: [],
          keywords: [],
          abilities: [],
          mana_cost: %{G: 1},
          power: 1,
          toughness: 1,
          controller_id: "seat1",
          owner_id: "seat1",
          counters: %{},
          attached_to: nil,
          damage_marked: 0
        }
      end

    # 1. Optional discard of 2 cards: flattened nested steps on success, and answered steps kept when step 3 fails.
    disc2 = %{
      id: 1,
      kind: :discard,
      message: "Discard 2 cards?",
      options: %{candidates: [11, 12, 13, 14], cards: hand, hand: hand, count: 2, optional?: true}
    }

    {ans_ok, trace_ok, ctx_ok} = DecisionClient.answer_prompt(proj, disc2, [], multi_q_ctx([]))
    assert length(ans_ok) == 2
    assert trace_ok.fallback? == false
    assert ctx_ok.stats.fallbacks == 0

    assert Enum.map(trace_ok.sub_decisions, & &1.question_key) == [
             "opt_discard",
             "discard_1",
             "discard_2"
           ]

    assert Enum.map(trace_ok.sub_decisions, & &1.fallback?) == [false, false, false]

    assert Enum.map(trace_ok.prompt_requests, & &1.label) == [
             "Discard 2 cards (optional)?",
             "Pick #1 of 2",
             "Pick #2 of 2"
           ]

    {_ans_fail3, trace_fail3, ctx_fail3} =
      DecisionClient.answer_prompt(proj, disc2, [], multi_q_ctx([2]))

    assert trace_fail3.fallback? == true
    assert trace_fail3.fallback_reason =~ "discard_2"
    assert ctx_fail3.stats.fallbacks == 1
    assert length(trace_fail3.prompt_requests) == 3

    assert Enum.map(trace_fail3.prompt_requests, & &1.label) == [
             "Discard 2 cards (optional)?",
             "Pick #1 of 2",
             "Pick #2 of 2"
           ]

    assert Enum.map(trace_fail3.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "opt_discard",
             "discard_1",
             "discard_2"
           ]

    assert Enum.map(trace_fail3.sub_decisions, & &1.question_key) == [
             "opt_discard",
             "discard_1",
             "discard_2"
           ]

    assert Enum.map(trace_fail3.sub_decisions, & &1.fallback?) == [false, false, true]
    [_, pick1_sub, pick2_sub] = trace_fail3.sub_decisions
    assert map_size(pick1_sub.choice_probabilities) == 4
    assert pick2_sub.options == []

    # 2. Sequential targets (2 targets, fail on 2nd call): keeps tgt_1 sub & prompt.
    tgt2 = %{
      id: 2,
      kind: :choose_targets,
      message: "Choose 2 targets",
      options: %{
        legal_targets: [{:object, 3}, {:object, 4}, {:object, 5}],
        min_targets: 2,
        max_targets: 2,
        description: "Tap two target creatures"
      }
    }

    {_t_ans, t_trace, t_ctx} = DecisionClient.answer_prompt(proj, tgt2, [], multi_q_ctx([1]))
    assert t_trace.fallback? == true
    assert t_trace.fallback_reason =~ "tgt_2"
    assert t_ctx.stats.fallbacks == 1
    assert length(t_trace.prompt_requests) == 2
    assert Enum.map(t_trace.prompt_requests, & &1.label) == ["Target #1 of 2", "Target #2 of 2"]

    assert Enum.map(t_trace.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "tgt_1",
             "tgt_2"
           ]

    assert Enum.map(t_trace.sub_decisions, & &1.question_key) == ["tgt_1", "tgt_2"]
    assert Enum.map(t_trace.sub_decisions, & &1.fallback?) == [false, true]
    assert map_size(hd(t_trace.sub_decisions).choice_probabilities) == 3

    # 3. Sequential attackers (5 distinct creatures -> >20 combinations -> sequential mode, fail on 2nd call).
    extra_atks =
      for i <- 31..35 do
        %{
          hd(proj.battlefield)
          | object_id: i,
            name: "Attacker #{i}",
            power: 36 - i,
            toughness: 2
        }
      end

    proj_atks = %{proj | battlefield: extra_atks}

    atk_prompt = %{
      id: 3,
      kind: :declare_attackers,
      message: "Declare attackers",
      options: %{candidates: Enum.to_list(31..35), valid_targets: [{:player, "seat2"}]}
    }

    {_a_ans, a_trace, a_ctx} =
      DecisionClient.answer_prompt(proj_atks, atk_prompt, [], multi_q_ctx([1]))

    assert a_trace.fallback? == true
    assert a_trace.fallback_reason =~ "atk_32"
    assert a_ctx.stats.fallbacks == 1
    assert length(a_trace.prompt_requests) == 2

    assert Enum.map(a_trace.prompt_requests, &(Map.keys(&1.questions) |> hd())) == [
             "atk_31",
             "atk_32"
           ]

    assert Enum.map(a_trace.sub_decisions, & &1.question_key) == ["atk_31", "atk_32"]
    assert Enum.map(a_trace.sub_decisions, & &1.fallback?) == [false, true]
    assert map_size(hd(a_trace.sub_decisions).choice_probabilities) == 2
  end

  test "combined traces record question_key, asymmetric per-step probabilities, labels, tokens, sampled_non_top?, and all-fallback metric" do
    proj = multi_q_proj()
    # Give both attackers the exact same name so only question_key distinguishes them.
    bf =
      Enum.map(proj.battlefield, fn
        %{object_id: id} = obj when id in [1, 2] -> %{obj | name: "Bear"}
        obj -> obj
      end)

    proj_same = %{proj | battlefield: bf}

    spec = fn bs ->
      %{
        power: 5,
        blockers: bs,
        trample?: false,
        attack_target: nil,
        lethal: Map.new(bs, &{&1, 2})
      }
    end

    dmg = %{
      id: 1,
      kind: :assign_combat_damage,
      message: "Assign combat damage",
      options: %{attackers: %{1 => spec.([3, 4]), 2 => spec.([5, 6])}}
    }

    # 1. Asymmetric per-step probabilities, prompt labels, question_keys, and summed input tokens over HTTP.
    call_n = :atomics.new(1, [])

    http_fun = fn _url, _headers, body ->
      n = :atomics.add_get(call_n, 1, 1)
      decoded = JSON.decode!(body)
      [{qkey, %{"criteria" => crit}}] = Map.to_list(decoded["questions"])
      [k0, k1] = crit |> Map.keys() |> Enum.sort()
      {p0, p1, toks} = if n == 1, do: {0.73, 0.27, 111}, else: {0.36, 0.64, 222}
      best = if p0 >= p1, do: k0, else: k1

      resp = %{
        "answers" => %{qkey => %{"choice" => best, "probabilities" => %{k0 => p0, k1 => p1}}},
        "usage" => %{"total_input_tokens" => toks}
      }

      {:ok, {200, [], JSON.encode!(resp)}}
    end

    ctx_http =
      DecisionClient.new_ctx(
        backend: :jev,
        api_key: "stub",
        http_fun: http_fun
      )

    {_ans, trace, _} = DecisionClient.answer_prompt(proj_same, dmg, [], ctx_http)
    assert trace.fallback? == false
    assert trace.metric == :probability
    assert trace.input_tokens == 333
    assert Enum.map(trace.prompt_requests, & &1.label) == ["Bear (4/4)", "Bear (4/4)"]
    assert Enum.map(trace.sub_decisions, & &1.question_key) == ["dmg_1", "dmg_2"]

    [s1, s2] = trace.sub_decisions
    assert Enum.sort(Map.values(s1.choice_probabilities)) == [0.27, 0.73]
    assert Enum.sort(Map.values(s2.choice_probabilities)) == [0.36, 0.64]
    assert_in_delta s1.top_prob, 0.73, 0.001
    assert_in_delta s2.top_prob, 0.64, 0.001

    # 2. Same-name attackers under both-order debiasing match their two prompts by question_key.
    debias_scorer = fn req ->
      [{qkey, %{"criteria" => crit}}] = Map.to_list(req.questions)
      [k0, k1] = crit |> Map.keys() |> Enum.sort()
      {p0, p1} = if qkey == "dmg_1", do: {0.55, 0.45}, else: {0.52, 0.48}
      {:ok, %{qkey => %{"choice" => k0, "probabilities" => %{k0 => p0, k1 => p1}}}}
    end

    ctx_debias =
      DecisionClient.new_ctx(backend: :local, local_scorer: debias_scorer, debias_margin: 0.9)

    {_ans_d, trace_d, _} = DecisionClient.answer_prompt(proj_same, dmg, [], ctx_debias)
    assert length(trace_d.prompt_requests) == 4
    assert Enum.map(trace_d.sub_decisions, & &1.question_key) == ["dmg_1", "dmg_2"]

    for sub <- trace_d.sub_decisions do
      matching =
        Enum.filter(trace_d.prompt_requests, &Map.has_key?(&1.questions, sub.question_key))

      assert length(matching) == 2
    end

    # 3. sampled_non_top? propagates when any step samples a non-top option at temperature > 0.
    non_top_scorer = fn req ->
      [{qkey, %{"criteria" => crit}}] = Map.to_list(req.questions)
      [k0, k1] = crit |> Map.keys() |> Enum.sort()

      probs =
        if qkey == "dmg_1", do: %{k0 => 0.51, k1 => 0.49}, else: %{k0 => 0.9999, k1 => 0.0001}

      {:ok, %{qkey => %{"choice" => k0, "probabilities" => probs}}}
    end

    sampled_any? =
      Enum.any?(1..40, fn seed ->
        ctx_s =
          DecisionClient.new_ctx(
            backend: :local,
            local_scorer: non_top_scorer,
            temperature: 1.0,
            seed: seed
          )

        {_, t_s, _} = DecisionClient.answer_prompt(proj, dmg, [], ctx_s)
        t_s.sampled_non_top?
      end)

    assert sampled_any?

    # 4. When every step falls back, combined trace uses :heuristic metric and fallback headline.
    {_ans_all_fb, trace_all_fb, ctx_all_fb} =
      DecisionClient.answer_prompt(proj, dmg, [], multi_q_ctx([0, 1]))

    assert trace_all_fb.fallback? == true
    assert trace_all_fb.metric == :heuristic
    assert trace_all_fb.headline == "Fallback to heuristic"
    assert trace_all_fb.fallback_reason =~ "dmg_1"
    assert trace_all_fb.fallback_reason =~ "dmg_2"
    assert ctx_all_fb.stats.fallbacks == 2
    assert Enum.map(trace_all_fb.sub_decisions, & &1.question_key) == ["dmg_1", "dmg_2"]
    assert Enum.all?(trace_all_fb.sub_decisions, & &1.fallback?)

    # 5. Partition (scry 6) records each card's question_key on its sub_decision.
    [card | _] = proj.players["seat1"].hand
    scry_cards = for id <- 101..106, do: %{card | object_id: id, name: "Card #{id}"}
    scry_prompt = %{id: 9, kind: :scry, message: "Scry 6", options: %{cards: scry_cards}}

    {_scry_ans, scry_trace, _} =
      DecisionClient.answer_prompt(proj, scry_prompt, [], multi_q_ctx([]))

    assert Enum.map(scry_trace.sub_decisions, & &1.question_key) ==
             Enum.map(101..106, &"c_#{&1}")
  end

  test "timed-out and oversized scorer errors keep error kind and short reason without request dumps" do
    proj = sample_proj()
    prompt = %{id: 1, kind: :confirm_may, message: "Draw?", options: %{}}

    {:ok, slow} = Agent.start_link(fn -> 0 end)

    gs_scorer = fn req ->
      Agent.get(
        slow,
        fn _ ->
          Process.sleep(80)
          req.observation
        end,
        10
      )
    end

    {_, trace_gs, ctx_gs} =
      DecisionClient.answer_prompt(
        proj,
        prompt,
        [],
        DecisionClient.new_ctx(backend: :local, local_scorer: gs_scorer)
      )

    assert trace_gs.fallback? == true
    assert trace_gs.fallback_reason == "{:scorer_exit, {:timeout, {GenServer, :call}}}"
    assert ctx_gs.stats.api_errors == 1

    task_scorer = fn _req ->
      t =
        Task.async(fn ->
          Process.sleep(80)
          {:ok, %{}}
        end)

      Task.await(t, 10)
    end

    {_, trace_task, _} =
      DecisionClient.answer_prompt(
        proj,
        prompt,
        [],
        DecisionClient.new_ctx(backend: :local, local_scorer: task_scorer)
      )

    assert trace_task.fallback? == true
    assert trace_task.fallback_reason == "{:scorer_exit, {:timeout, {Task, :await}}}"

    huge_raise = fn req -> raise "boom: " <> String.duplicate(req.observation, 4) end

    {_, trace_raise, _} =
      DecisionClient.answer_prompt(
        proj,
        prompt,
        [],
        DecisionClient.new_ctx(backend: :local, local_scorer: huge_raise)
      )

    assert trace_raise.fallback? == true
    assert trace_raise.fallback_reason =~ "scorer_exception"
    assert byte_size(trace_raise.fallback_reason) < 200

    huge_throw = fn req -> throw(%{huge: String.duplicate(req.observation, 4)}) end

    {_, trace_throw, _} =
      DecisionClient.answer_prompt(
        proj,
        prompt,
        [],
        DecisionClient.new_ctx(backend: :local, local_scorer: huge_throw)
      )

    assert trace_throw.fallback? == true
    assert trace_throw.fallback_reason =~ "scorer_throw"
    assert byte_size(trace_throw.fallback_reason) < 200
  end

  test "score-based steps and :score_only mode record question keys matching prompt_requests" do
    proj = multi_q_proj()
    [card | _] = proj.players["seat1"].hand
    cards = for id <- 201..205, do: %{card | object_id: id, name: "Card #{id}"}

    # 1. run_pick_k_by_score (pick 4 of 5 cards -> score batch), success and failure
    pick4_prompt = %{
      id: 1,
      kind: :discard,
      message: "Discard 4 cards",
      options: %{candidates: Enum.map(cards, & &1.object_id), cards: cards, hand: cards, count: 4}
    }

    {_ans_pk, trace_pk, _} =
      DecisionClient.answer_prompt(proj, pick4_prompt, [], multi_q_ctx([]))

    assert trace_pk.metric == :score
    assert trace_pk.fallback? == false
    assert [pk_req] = trace_pk.prompt_requests
    assert length(trace_pk.sub_decisions) == 5

    assert Enum.sort(Enum.map(trace_pk.sub_decisions, & &1.question_key)) ==
             Enum.sort(Map.keys(pk_req.questions))

    assert Enum.sort(trace_pk.question_keys) == Enum.sort(Map.keys(pk_req.questions))

    {_ans_pk_f, trace_pk_f, _} =
      DecisionClient.answer_prompt(proj, pick4_prompt, [], multi_q_ctx([0]))

    assert trace_pk_f.fallback? == true
    assert [pk_fail_req] = trace_pk_f.prompt_requests
    assert Enum.all?(trace_pk_f.sub_decisions, & &1.fallback?)

    assert Enum.sort(Enum.map(trace_pk_f.sub_decisions, & &1.question_key)) ==
             Enum.sort(Map.keys(pk_fail_req.questions))

    # 2. rank_by_score (order 5 library cards -> :score), success and failure
    order_prompt = %{
      id: 2,
      kind: :order_library_cards,
      message: "Order top 5",
      options: %{cards: cards, destination: :top}
    }

    {_ans_rk, trace_rk, _} =
      DecisionClient.answer_prompt(proj, order_prompt, [], multi_q_ctx([]))

    assert trace_rk.metric == :score
    assert trace_rk.fallback? == false
    assert [rk_req] = trace_rk.prompt_requests
    assert length(trace_rk.sub_decisions) == 5

    assert Enum.sort(Enum.map(trace_rk.sub_decisions, & &1.question_key)) ==
             Enum.sort(Map.keys(rk_req.questions))

    assert Enum.sort(trace_rk.question_keys) == Enum.sort(Map.keys(rk_req.questions))

    {_ans_rk_f, trace_rk_f, _} =
      DecisionClient.answer_prompt(proj, order_prompt, [], multi_q_ctx([0]))

    assert trace_rk_f.fallback? == true
    assert [rk_fail_req] = trace_rk_f.prompt_requests

    assert Enum.sort(Enum.map(trace_rk_f.sub_decisions, & &1.question_key)) ==
             Enum.sort(Map.keys(rk_fail_req.questions))

    # 3. pick_targets_by_score (min 0, max 2 targets), both multi-target and 1-target
    tgt_prompt = %{
      id: 3,
      kind: :choose_targets,
      message: "Choose up to 2 targets",
      options: %{
        legal_targets: [{:object, 3}, {:object, 4}, {:object, 5}],
        min_targets: 0,
        max_targets: 2,
        description: "Tap up to two creatures"
      }
    }

    {_ans_t, trace_t, _} = DecisionClient.answer_prompt(proj, tgt_prompt, [], multi_q_ctx([]))
    assert trace_t.metric == :score
    assert trace_t.fallback? == false
    assert [t_req] = trace_t.prompt_requests

    assert Enum.sort(Enum.map(trace_t.sub_decisions, & &1.question_key)) ==
             Enum.sort(Map.keys(t_req.questions))

    assert Enum.sort(trace_t.question_keys) == Enum.sort(Map.keys(t_req.questions))

    single_tgt_prompt = put_in(tgt_prompt, [:options, :legal_targets], [{:object, 3}])

    {_ans_t1, trace_t1, _} =
      DecisionClient.answer_prompt(proj, single_tgt_prompt, [], multi_q_ctx([]))

    assert [t1_req] = trace_t1.prompt_requests
    assert trace_t1.question_key == "t_0"
    assert Map.has_key?(t1_req.questions, trace_t1.question_key)
    assert [%{question_key: "t_0"}] = trace_t1.sub_decisions

    # 4. :score_only mode never records an unmatched question_key and matches prompt_requests exactly
    score_only_scorer = fn req ->
      answers = Map.new(req.questions, fn {k, %{"type" => "score"}} -> {k, %{"score" => 3.0}} end)
      {:ok, answers}
    end

    ctx_so =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer: score_only_scorer,
        shared_choice_mode: :score_only
      )

    {_act_so, trace_so, _} =
      DecisionClient.choose_action(sample_proj(), [:pass_priority, {:play_land, 11}], [], ctx_so)

    assert trace_so.fallback? == false
    refute Map.has_key?(trace_so, :question_key)
    assert [so_req] = trace_so.prompt_requests
    assert length(trace_so.question_keys) == 2

    assert Enum.sort(trace_so.question_keys) == Enum.sort(Map.keys(so_req.questions))
    assert Enum.all?(trace_so.question_keys, &Map.has_key?(so_req.questions, &1))

    # :score_only on failure also preserves prompt_requests and matching question_keys
    ctx_so_fail =
      DecisionClient.new_ctx(
        backend: :local,
        local_scorer: fn _ -> {:error, :boom} end,
        shared_choice_mode: :score_only
      )

    {_act_sof, trace_sof, _} =
      DecisionClient.choose_action(
        sample_proj(),
        [:pass_priority, {:play_land, 11}],
        [],
        ctx_so_fail
      )

    assert trace_sof.fallback? == true
    refute Map.has_key?(trace_sof, :question_key)
    assert [sof_req] = trace_sof.prompt_requests
    assert Enum.sort(trace_sof.question_keys) == Enum.sort(Map.keys(sof_req.questions))

    # Combined :score_only steps (2 attackers) have distinct question_keys matching each prompt
    spec = fn bs ->
      %{
        power: 5,
        blockers: bs,
        trample?: false,
        attack_target: nil,
        lethal: Map.new(bs, &{&1, 2})
      }
    end

    dmg = %{
      id: 4,
      kind: :assign_combat_damage,
      message: "Assign combat damage",
      options: %{attackers: %{1 => spec.([3, 4]), 2 => spec.([5, 6])}}
    }

    {_dmg_ans, dmg_trace, _} = DecisionClient.answer_prompt(proj, dmg, [], ctx_so)
    assert length(dmg_trace.sub_decisions) == 2
    assert length(dmg_trace.prompt_requests) == 2

    for sub <- dmg_trace.sub_decisions do
      refute Map.has_key?(sub, :question_key)
      assert is_list(sub.question_keys) and sub.question_keys != []

      matching =
        Enum.filter(dmg_trace.prompt_requests, fn pr ->
          Enum.all?(sub.question_keys, &Map.has_key?(pr.questions, &1))
        end)

      assert length(matching) == 1
    end
  end

  test "failed steps record their own prompt and failed reversed-order debias keeps first prompt and tokens" do
    # 1. Single failed ask_noul over HTTP 401 records its own prompt_request
    http_401 = fn _url, _headers, _body -> {:ok, {401, [], ~s({"error":"denied"})}} end

    ctx_401 = DecisionClient.new_ctx(backend: :jev, api_key: "stub", http_fun: http_401)
    may_prompt = %{id: 1, kind: :confirm_may, message: "Draw?", options: %{}}

    {_ans_n, trace_n, _} = DecisionClient.answer_prompt(sample_proj(), may_prompt, [], ctx_401)
    assert trace_n.fallback? == true
    assert [n_req] = trace_n.prompt_requests
    assert n_req.field == "state"
    assert Map.has_key?(n_req.questions, "may")

    # 2. HTTP 200 with invalid answer records its prompt_request AND billed input_tokens
    http_bad_200 = fn _url, _headers, _body ->
      resp = %{"answers" => %{"may" => nil}, "usage" => %{"total_input_tokens" => 321}}
      {:ok, {200, [], JSON.encode!(resp)}}
    end

    ctx_bad_200 = DecisionClient.new_ctx(backend: :jev, api_key: "stub", http_fun: http_bad_200)

    {_ans_b, trace_b, _} =
      DecisionClient.answer_prompt(sample_proj(), may_prompt, [], ctx_bad_200)

    assert trace_b.fallback? == true
    assert trace_b.input_tokens == 321
    assert [b_req] = trace_b.prompt_requests
    assert Map.has_key?(b_req.questions, "may")

    # 3. Failed partition (scry 6) records its prompt_request and per-card fallback question_keys
    proj = sample_proj()
    [card | _] = proj.players["seat1"].hand
    scry_cards = for id <- 301..306, do: %{card | object_id: id, name: "Card #{id}"}
    scry_prompt = %{id: 2, kind: :scry, message: "Scry 6", options: %{cards: scry_cards}}

    {_ans_scry, trace_scry, _} = DecisionClient.answer_prompt(proj, scry_prompt, [], ctx_401)
    assert trace_scry.fallback? == true
    assert [scry_req] = trace_scry.prompt_requests
    assert Enum.sort(trace_scry.question_keys) == Enum.sort(Map.keys(scry_req.questions))

    assert Enum.sort(Enum.map(trace_scry.sub_decisions, & &1.question_key)) ==
             Enum.sort(Map.keys(scry_req.questions))

    # 4. Failed reversed-order debias call keeps the first prompt, its tokens, AND the failed second prompt
    for {second_reply, expected_tokens} <- [
          {{:ok, {401, [], ~s({"error":"second call failed"})}}, 410},
          {{:ok,
            {200, [],
             JSON.encode!(%{
               "answers" => %{"action" => nil},
               "usage" => %{"total_input_tokens" => 395}
             })}}, 805}
        ] do
      counter = :atomics.new(1, [])

      http_fun = fn _endpoint, _headers, body ->
        call_n = :atomics.add_get(counter, 1, 1)

        if call_n == 1 do
          criteria = JSON.decode!(body)["questions"]["action"]["criteria"]
          [k1, k2] = Map.keys(criteria) |> Enum.sort()

          resp =
            JSON.encode!(%{
              "answers" => %{
                "action" => %{"choice" => k1, "probabilities" => %{k1 => 0.52, k2 => 0.48}}
              },
              "usage" => %{"total_input_tokens" => 410}
            })

          {:ok, {200, [], resp}}
        else
          second_reply
        end
      end

      ctx_deb =
        DecisionClient.new_ctx(
          backend: :jev,
          api_key: "stub",
          http_fun: http_fun,
          debias_margin: 0.20
        )

      {_action, trace_deb, next_ctx} =
        DecisionClient.choose_action(
          sample_proj(),
          [:pass_priority, {:play_land, 11}],
          [],
          ctx_deb
        )

      assert :atomics.get(counter, 1) == 2
      assert trace_deb.fallback? == true
      assert trace_deb.input_tokens == expected_tokens
      assert next_ctx.stats.api_errors == 1
      assert next_ctx.stats.fallbacks == 1
      assert [fwd_req, rev_req] = trace_deb.prompt_requests

      assert fwd_req.questions["action"]["criteria"]["o000"] ==
               rev_req.questions["action"]["criteria"]["o001"]

      assert fwd_req.questions["action"]["criteria"]["o001"] ==
               rev_req.questions["action"]["criteria"]["o000"]
    end
  end
end
