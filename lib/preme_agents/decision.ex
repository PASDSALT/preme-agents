defmodule PremeAgents.Decision do
  @moduledoc """
  Numbered decisions for synchronous players. Pass `scorer/1` as the local
  scorer in DecisionClient. A selector receives only the player projection,
  observation, kind, question key, instructions and ordered labels. Return a
  one-based index. A batch produces one callback per question in key order.

  DecisionClient owns engine terms, tracing, validation and final decoding.
  The selector never receives credentials, the card store or the client context.
  """

  @type menu :: %{
          view: map(),
          observation: String.t(),
          kind: atom(),
          key: String.t(),
          question: String.t(),
          labels: [String.t()]
        }
  @spec scorer((menu() -> pos_integer())) :: function()
  def scorer(select) when is_function(select, 1) do
    fn request ->
      request.questions
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce_while({:ok, %{}}, fn {key, q}, {:ok, answers} ->
        options = options(q)

        menu = %{
          view: request.proj,
          observation: request.observation,
          kind: request.kind,
          key: key,
          question: q["instructions"],
          labels: Enum.map(options, &elem(&1, 0))
        }

        case select.(menu) do
          i when is_integer(i) and i > 0 and i <= length(options) ->
            {_, value} = Enum.at(options, i - 1)
            {:cont, {:ok, Map.put(answers, key, answer(q, value))}}

          _ ->
            {:halt, {:error, {:invalid_selection, key}}}
        end
      end)
    end
  end

  defp options(%{"type" => "choice", "criteria" => criteria}) do
    for {key, label} <- Enum.sort(criteria), do: {label, key}
  end

  defp options(%{"type" => "noul"}), do: [{"Yes", 1.0}, {"No", 0.0}]
  defp options(%{"type" => "score", "criteria" => levels}), do: Enum.with_index(levels)

  defp answer(%{"type" => "choice", "criteria" => criteria}, selected) do
    probs = Map.new(criteria, fn {k, _} -> {k, if(k == selected, do: 1.0, else: 0.0)} end)
    %{"choice" => selected, "probabilities" => probs}
  end

  defp answer(%{"type" => type}, value), do: %{type => value}

  @doc false
  def index(items, rng) do
    {shuffled, rng} = shuffle(items, rng)

    indexed =
      Enum.with_index(shuffled, fn {value, label, pretty}, i ->
        {"o" <> String.pad_leading(Integer.to_string(i), 3, "0"), value, label, pretty}
      end)

    {indexed, rng}
  end

  @doc false
  def valid_answer?(%{"type" => "noul"}, %{"noul" => p}), do: probability?(p)

  def valid_answer?(%{"type" => "score", "criteria" => levels}, %{"score" => n}),
    do: is_number(n) and n >= 0 and n <= length(levels) - 1

  def valid_answer?(
        %{"type" => "choice", "criteria" => criteria},
        %{"probabilities" => ps} = answer
      )
      when is_map(ps) do
    map_size(ps) == map_size(criteria) and
      Enum.all?(criteria, fn {k, _} -> probability?(ps[k]) end) and
      Enum.any?(ps, fn {_, p} -> p > 0 end) and
      (not Map.has_key?(answer, "choice") or Map.has_key?(criteria, answer["choice"]))
  end

  def valid_answer?(_, _), do: false
  defp probability?(p), do: is_number(p) and p >= 0 and p <= 1

  defp shuffle(list, rng) do
    {keyed, rng} =
      Enum.map_reduce(list, rng, fn item, r ->
        {k, r2} = :rand.uniform_s(r)
        {{k, item}, r2}
      end)

    {keyed |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)), rng}
  end
end
