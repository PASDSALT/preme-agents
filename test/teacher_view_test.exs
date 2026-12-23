defmodule PremeAgents.TeacherViewTest do
  use ExUnit.Case
  alias Preme.Playtest.Session

  test "recorded teacher sees every PREME field at each decision" do
    {a, b, setup} = PremeAgents.Demo.setup()
    store = setup[:card_store]
    parent = self()

    scorer = fn req ->
      send(parent, {:view, req.proj})

      {:ok,
       Map.new(req.questions, fn {key, q} ->
         answer =
           case q["type"] do
             "choice" ->
               keys = Map.keys(q["criteria"])
               %{"probabilities" => Map.new(keys, &{&1, 1 / length(keys)})}

             "noul" ->
               %{"noul" => 0.9}

             "score" ->
               %{"score" => 2.0}
           end

         {key, answer}
       end)}
    end

    sink = fn a -> if a.outcome == :started, do: send(parent, {:attempt, a.attempt_index}) end

    opts = [
      seed: 7,
      max_turns: 10,
      seat1_backend: :local,
      seat2_backend: :local,
      seat1_client_opts: [local_scorer: scorer],
      seat2_client_opts: [local_scorer: scorer],
      on_attempt: sink
    ]

    {:ok, r, d} = PremeAgents.record_with_diagnostics(a, b, opts ++ setup)

    {:awaiting_input, _, _, initial, _} =
      Preme.Engine.new_game(%{
        turn_order: d.turn_order,
        decks: d.decks,
        seed: d.seed,
        player_names: Map.new(r.seats, fn {id, p} -> {id, p.display_name} end),
        predefined_tokens: Preme.CardStore.predefined_tokens(store)
      })

    {_, _, n} =
      Enum.reduce(d.attempts, {initial, Session.new(), 0}, fn a, {state, session, n} ->
        n = compare(state, a.attempt_index, n)

        {res, rec, session} =
          Session.run(session, state, a.player_id, a.action,
            card_store: store,
            manland_exclude_oid: a.manland_exclude_oid
          )

        assert rec.outcome == a.outcome

        next =
          case res do
            {:ok, s, _} -> s
            _ -> state
          end

        {next, session, n}
      end)

    assert n > 10
    refute_received {:view, _}
  end

  defp compare(state, i, n) do
    receive do
      {:view, actual} ->
        # Sorting keywords keeps labels stable across VM map enumeration orders.
        expected = Preme.Projection.for_player(state, actual.viewer_id)
        assert normalize(actual) == normalize(expected)
        compare(state, i, n + 1)

      {:attempt, ^i} ->
        n
    after
      0 -> flunk("missing attempt #{i}")
    end
  end

  defp normalize(xs) when is_list(xs), do: Enum.map(xs, &normalize/1)

  defp normalize(m) when is_map(m),
    do:
      Map.new(Map.to_list(m), fn
        {:keywords, xs} when is_list(xs) -> {:keywords, Enum.sort(xs)}
        {k, v} -> {k, normalize(v)}
      end)

  defp normalize(x), do: x
end
