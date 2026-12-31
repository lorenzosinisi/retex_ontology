defmodule RetexOntology.Validator do
  @moduledoc """
  Checks the facts against the model. Unlike OWL, which would infer a type from a
  property's domain, this treats a mismatch as a mistake: that is what you want when an
  agent writes facts.

  Kinds: `:model` (the fact doesn't fit the schema), `:rule` (a `violation` rule
  matched) and `:gap` (something required is missing).
  """

  alias RetexOntology, as: O
  alias RetexOntology.{Pattern, Schema}

  @doc "All problems, as `%{kind:, severity:, message:}`."
  def run(onto) do
    typed =
      onto.by_p |> Map.get("is_a", []) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    (model(onto, typed) ++ cardinality(onto) ++ disjoint(onto, typed) ++ rules(onto) ++ gaps(onto))
    |> Enum.uniq()
    |> Enum.sort_by(&{&1.severity != :error, &1.message})
  end

  # Facts from the model's own axioms are skipped: their cause is already reported.
  defp model(onto, typed) do
    from_rules =
      for {t, {rule, _}} <- onto.derived, not onto.rules[rule].axiom?, do: t

    Enum.flat_map(Map.keys(onto.asserted) ++ from_rules, fn {_s, p, _o} = t ->
      case Schema.property(onto.schema, p) do
        nil -> [problem(:model, "#{O.show(t)}: unknown property #{p}")]
        prop -> domain(prop, t, typed) ++ range(onto.schema, prop, t, typed)
      end
    end)
  end

  defp domain(%{"domain" => domain}, {s, p, _o} = t, typed) do
    domain = List.wrap(domain)

    if domain == [] or Enum.any?(domain, &(&1 in Map.get(typed, s, []))) do
      []
    else
      [
        problem(
          :model,
          "#{O.show(t)}: #{p} is for #{either(domain)}, but #{s} #{types(typed, s)}"
        )
      ]
    end
  end

  defp domain(_prop, _t, _typed), do: []

  defp range(schema, _prop, {s, "is_a", class}, _typed) do
    if Map.has_key?(schema["classes"], class),
      do: [],
      else: [problem(:model, "#{s} is_a #{class}: unknown class #{class}")]
  end

  defp range(_schema, %{"range" => %{"enum" => values}}, {_s, _p, o} = t, _typed) do
    if o in values,
      do: [],
      else: [problem(:model, "#{O.show(t)}: must be one of #{Enum.join(values, ", ")}")]
  end

  defp range(schema, %{"range" => range}, {_s, p, o} = t, typed) do
    {classes, datatypes} = range |> List.wrap() |> Enum.split_with(&schema["classes"][&1])

    cond do
      Enum.any?(datatypes, &datatype?(&1, o)) ->
        []

      Enum.any?(classes, &(&1 in Map.get(typed, o, []))) ->
        []

      classes == [] ->
        [problem(:model, "#{O.show(t)}: expected #{Enum.join(datatypes, " or ")}")]

      true ->
        [
          problem(
            :model,
            "#{O.show(t)}: #{p} points at #{either(classes)}, but #{o} #{types(typed, o)}"
          )
        ]
    end
  end

  @doc false
  def datatype?("string", v), do: is_binary(v)
  def datatype?("number", v), do: is_number(v)
  def datatype?("integer", v), do: is_integer(v)
  def datatype?("boolean", v), do: is_boolean(v)
  def datatype?("date", v), do: is_binary(v) and match?({:ok, _}, Date.from_iso8601(v))
  def datatype?(_class, _v), do: false

  defp cardinality(onto) do
    for {p, %{"max" => max}} <- onto.schema["properties"],
        {s, values} <- onto.by_p |> Map.get(p, []) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)),
        length(values) > max do
      shown = values |> Enum.sort() |> Enum.map_join(", ", &O.show_value/1)
      problem(:model, "#{s} has #{length(values)} values for #{p} (at most #{max}): #{shown}")
    end
  end

  defp disjoint(onto, typed) do
    pairs =
      for {a, class} <- onto.schema["classes"],
          b <- List.wrap(class["disjoint_with"]),
          uniq: true,
          do: Enum.sort([a, b])

    for [a, b] <- pairs, {s, types} <- typed, a in types and b in types do
      problem(:model, "#{s} can't be both #{a} and #{b}")
    end
  end

  defp rules(onto) do
    for {rule_id, bindings, _premises} <- onto.matches,
        rule = onto.rules[rule_id],
        O.none?(onto, rule.negated, bindings) do
      message = "#{Pattern.fill(rule.violation, bindings)} [rule #{rule_id}]"
      problem(:rule, message, String.to_existing_atom(rule.severity))
    end
  end

  defp gaps(onto) do
    for {p, %{"required" => true, "domain" => domain}} <- onto.schema["properties"],
        class <- List.wrap(domain),
        s <- O.subjects(onto, "is_a", class),
        O.objects(onto, s, p) == [] do
      problem(:gap, "#{s} (#{class}) has no #{p}", :warning)
    end
  end

  defp problem(kind, message, severity \\ :error),
    do: %{kind: kind, severity: severity, message: message}

  defp either(classes), do: Enum.join(classes, " or ")

  defp types(typed, s) do
    case Map.get(typed, s) do
      nil -> "has no is_a yet"
      types -> "is a #{types |> Enum.sort() |> Enum.join(", ")}"
    end
  end
end
