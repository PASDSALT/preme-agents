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

  test "a scorer exception or invalid return is recorded and the match continues" do
    {a, b, opts} = PremeAgents.Demo.setup()

    for {scorer, reason} <- [
          {fn _ -> raise "boom" end, "boom"},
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
end
