defmodule RetexOntology.Pattern do
  @moduledoc """
  The condition syntax shared by rules, actions and queries.

      ["?s", "depends_on", "?d"]        a fact must exist
      ["?s", "tier", "<=", 1]           a fact must exist and its value must compare
      ["?a", "!=", "?b"]                compare two bound values
      ["not", "?s", "owned_by", "?t"]   no such fact exists

  `_` stands for anything. Operators: `= != < <= > >=`.
  """

  @ops ~w(= != < <= > >=)

  @doc "Parses a list of conditions into `%{patterns:, guards:, negated:}`."
  def parse(conditions) when is_list(conditions) and conditions != [] do
    conditions
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{patterns: [], guards: [], negated: []}}, fn {c, i}, {:ok, acc} ->
      case parse_one(c, i) do
        {:error, _} = error -> {:halt, error}
        parsed -> {:cont, {:ok, Map.merge(acc, parsed, fn _k, a, b -> a ++ b end)}}
      end
    end)
  end

  def parse(other),
    do: {:error, "conditions must be a non-empty list of lists, got #{inspect(other)}"}

  defp parse_one(["not" | rest], i) when length(rest) in [3, 4] do
    case parse_one(rest, "n#{i}") do
      %{patterns: [pattern]} = p -> %{negated: [{pattern, Map.get(p, :guards, [])}]}
      _ -> bad(["not" | rest])
    end
  end

  defp parse_one([a, op, b], _i) when op in @ops, do: %{guards: [{a, op, b}]}

  defp parse_one([s, p, o], i) when is_binary(s) and is_binary(p) and not is_list(o),
    do: %{patterns: [{wild(s, "s#{i}"), wild(p, "p#{i}"), wild(o, "o#{i}")}]}

  defp parse_one([s, p, op, value], i) when is_binary(s) and is_binary(p) and op in @ops do
    var = "?_v#{i}"
    %{patterns: [{wild(s, "s#{i}"), wild(p, "p#{i}"), var}], guards: [{var, op, value}]}
  end

  defp parse_one(other, _i), do: bad(other)

  defp bad(c) do
    {:error,
     ~s(can't read condition #{inspect(c)}; use [subject, property, object], ) <>
       ~s([subject, property, operator, value] or ["not", subject, property, object])}
  end

  defp wild("_", name), do: "?_" <> name
  defp wild(term, _name), do: term

  @doc "Named variables that a match is guaranteed to bind."
  def vars(%{patterns: patterns}) do
    MapSet.new(for {s, p, o} <- patterns, "?" <> _ = v <- [s, p, o], do: v)
  end

  @doc "Replaces variables with their values, in a triple or in text."
  def fill({s, p, o}, bindings),
    do: {fill_term(s, bindings), fill_term(p, bindings), fill_term(o, bindings)}

  def fill(text, bindings) when is_binary(text) do
    Regex.replace(~r/\?[A-Za-z_][A-Za-z0-9_]*/, text, fn var ->
      case bindings do
        %{^var => value} -> to_string(value)
        _ -> var
      end
    end)
  end

  defp fill_term("?" <> _ = var, bindings), do: Map.get(bindings, var, var)
  defp fill_term(term, _bindings), do: term
end
