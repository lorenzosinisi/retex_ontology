defmodule RetexOntology do
  @moduledoc """
  An ontology held in memory: a schema, the facts someone asserted, and everything
  the Retex network infers from them.

      {:ok, onto} = RetexOntology.new(schema)
      {:ok, onto} = RetexOntology.assert(onto, [{"checkout", "is_a", "Service"}])
      RetexOntology.query(onto, [["?s", "is_a", "Service"]])

  The struct is immutable, so trying something out is free: see `what_if/3`. To keep an
  ontology on disk use `RetexOntology.Store`.
  """

  alias RetexOntology.{Pattern, Rete, Schema, Validator}

  defstruct schema: nil,
            rules: %{},
            base: nil,
            net: nil,
            asserted: %{},
            derived: %{},
            by_p: %{},
            by_sp: %{},
            by_po: %{},
            by_s: %{},
            matches: []

  @type triple :: {String.t(), String.t(), String.t() | number() | boolean()}
  @type t :: %__MODULE__{}

  @doc "Compiles a schema into a network. `{:error, messages}` if the model has mistakes."
  def new(schema \\ %{}) do
    schema = Schema.new(schema)

    case Schema.check(schema) do
      [] ->
        rules = Schema.rules(schema)
        net = Enum.reduce(rules, Rete.new(), &Rete.add_rule(&2, &1.id, &1.patterns, &1.guards))

        {:ok,
         %__MODULE__{schema: schema, rules: Map.new(rules, &{&1.id, &1}), base: net, net: net}}

      errors ->
        {:error, errors}
    end
  end

  @doc "Adds facts and everything that follows from them. `meta` may hold `\"source\"`."
  def assert(%__MODULE__{} = onto, facts, meta \\ %{}) do
    with :ok <- well_formed(facts) do
      asserted = Map.merge(onto.asserted, Map.new(facts, &with_meta(&1, meta)))
      triples = Enum.map(facts, &triple/1)
      derived = Map.drop(onto.derived, triples)
      {:ok, infer(%{onto | asserted: asserted, derived: derived}, triples)}
    end
  end

  @doc "Removes asserted facts, along with whatever was inferred only because of them."
  def retract(%__MODULE__{} = onto, triples) do
    case Enum.reject(triples, &Map.has_key?(onto.asserted, &1)) do
      [] ->
        {:ok, rebuild(onto, Map.drop(onto.asserted, triples))}

      missing ->
        {:error,
         Enum.map(missing, fn t ->
           if fact?(onto, t),
             do: "#{show(t)} is inferred; retract the facts it rests on instead (see explain)",
             else: "#{show(t)} is not in the ontology"
         end)}
    end
  end

  @doc "Swaps the schema, keeping the asserted facts."
  def with_schema(%__MODULE__{} = onto, schema) do
    with {:ok, fresh} <- new(schema), do: {:ok, rebuild(fresh, onto.asserted)}
  end

  @doc """
  What would change if `add` were true (and `remove` weren't)? Nothing is stored.

  With `replace: true`, an added value takes the place of the current one for
  properties with `"max": 1`.
  """
  def what_if(%__MODULE__{} = onto, add, opts \\ []) do
    remove = Keyword.get(opts, :remove, [])
    replaced = if opts[:replace], do: replaced_by(onto, add), else: []

    with {:ok, next} <- retract(onto, Enum.uniq(remove ++ replaced)),
         {:ok, next} <- assert(next, add, opts[:meta] || %{}) do
      {:ok, diff(onto, next)}
    end
  end

  @doc "Facts that asserting `add` with replacement would push out."
  def replaced_by(onto, add) do
    for {s, p, o} <- Enum.map(add, &triple/1),
        match?(%{"max" => 1}, Schema.property(onto.schema, p)),
        old <- objects(onto, s, p),
        old != o and Map.has_key?(onto.asserted, {s, p, old}),
        uniq: true,
        do: {s, p, old}
  end

  @doc false
  def diff(before, next) do
    {old, new} = {MapSet.new(facts(before)), MapSet.new(facts(next))}
    {was, is} = {Validator.run(before), Validator.run(next)}

    %{
      ontology: next,
      added: new |> MapSet.difference(old) |> Enum.sort(),
      removed: old |> MapSet.difference(new) |> Enum.sort(),
      new_problems: is -- was,
      solved_problems: was -- is
    }
  end

  # -- inference -------------------------------------------------------------

  defp rebuild(onto, asserted) do
    fresh = %{
      onto
      | net: onto.base,
        asserted: asserted,
        derived: %{},
        by_p: %{},
        by_sp: %{},
        by_po: %{},
        by_s: %{},
        matches: []
    }

    infer(fresh, asserted |> Map.keys() |> Enum.sort())
  end

  defp infer(onto, triples), do: run(onto, :queue.from_list(triples))

  # Breadth first, so the first proof found for a fact is a short one.
  defp run(onto, queue) do
    case :queue.out(queue) do
      {:empty, _} ->
        onto

      {{:value, triple}, queue} ->
        if indexed?(onto, triple) do
          run(onto, queue)
        else
          {net, matches} = Rete.add_fact(onto.net, triple)

          {onto, queue} =
            Enum.reduce(matches, {index(%{onto | net: net}, triple), queue}, &fire/2)

          run(onto, queue)
        end
    end
  end

  defp fire({rule_id, bindings, premises} = match, {onto, queue}) do
    case onto.rules[rule_id] do
      %{violation: nil, heads: heads} ->
        Enum.reduce(heads, {onto, queue}, fn head, {onto, queue} ->
          triple = Pattern.fill(head, bindings)

          if fact?(onto, triple) do
            {onto, queue}
          else
            {put_in(onto.derived[triple], {rule_id, premises}), :queue.in(triple, queue)}
          end
        end)

      _violation ->
        {%{onto | matches: [match | onto.matches]}, queue}
    end
  end

  defp indexed?(onto, {s, p, o}), do: MapSet.member?(Map.get(onto.by_sp, {s, p}, MapSet.new()), o)

  defp index(onto, {s, p, o}) do
    put = fn map, key, value ->
      Map.update(map, key, MapSet.new([value]), &MapSet.put(&1, value))
    end

    %{
      onto
      | by_p: put.(onto.by_p, p, {s, o}),
        by_sp: put.(onto.by_sp, {s, p}, o),
        by_po: put.(onto.by_po, {p, o}, s),
        by_s: put.(onto.by_s, s, {p, o})
    }
  end

  # -- reading ---------------------------------------------------------------

  def fact?(onto, triple),
    do: Map.has_key?(onto.asserted, triple) or Map.has_key?(onto.derived, triple)

  @doc "All facts, asserted and inferred."
  def facts(onto), do: Map.keys(onto.asserted) ++ Map.keys(onto.derived)
  def objects(onto, s, p), do: onto.by_sp |> Map.get({s, p}, []) |> Enum.sort()
  def subjects(onto, p, o), do: onto.by_po |> Map.get({p, o}, []) |> Enum.sort()
  def about(onto, s), do: onto.by_s |> Map.get(s, []) |> Enum.sort()

  @doc "Facts as `Retex.Wme` structs, to feed another Retex or NeuralBridge network."
  def to_wmes(onto), do: for({s, p, o} <- Enum.sort(facts(onto)), do: Retex.Wme.new(s, p, o))

  @doc "All ways to satisfy the conditions, as a list of bindings. Syntax: `RetexOntology.Pattern`."
  def query(onto, conditions, bindings \\ %{}) do
    with {:ok, parsed} <- Pattern.parse(conditions) do
      bound = MapSet.union(Pattern.vars(parsed), MapSet.new(Map.keys(bindings)))

      case for {a, _, b} <- parsed.guards, "?" <> _ = v <- [a, b], v not in bound, do: v do
        [] ->
          results =
            onto
            |> solve(parsed.patterns, [bindings])
            |> Enum.filter(&(holds?(parsed.guards, &1) and none?(onto, parsed.negated, &1)))
            |> Enum.map(&Map.reject(&1, fn {k, _} -> String.starts_with?(k, "?_") end))
            |> Enum.uniq()
            |> Enum.sort()

          {:ok, results}

        [v | _] ->
          {:error, "#{v} is compared but never bound"}
      end
    end
  end

  @doc false
  def none?(onto, negated, bindings) do
    Enum.all?(negated, fn {pattern, guards} ->
      onto |> solve([pattern], [bindings]) |> Enum.all?(&(not holds?(guards, &1)))
    end)
  end

  defp holds?(guards, bindings), do: Enum.all?(guards, &Rete.guard?(&1, bindings))

  defp solve(_onto, _patterns, []), do: []
  defp solve(_onto, [], solutions), do: solutions

  defp solve(onto, patterns, [sample | _] = solutions) do
    next = Enum.min_by(patterns, &cost(onto, Pattern.fill(&1, sample)))

    solutions =
      for bindings <- solutions,
          {s, p, o} <- candidates(onto, Pattern.fill(next, bindings)),
          {sv, pv, ov} = next,
          {:ok, b} <- [Rete.bind(bindings, sv, s)],
          {:ok, b} <- [Rete.bind(b, pv, p)],
          {:ok, b} <- [Rete.bind(b, ov, o)],
          do: b

    solve(onto, List.delete(patterns, next), solutions)
  end

  defp cost(onto, {s, p, o}) do
    case {var?(s), var?(p), var?(o)} do
      {false, false, _} -> 0
      {true, false, false} -> 1 + set_size(onto.by_po, {p, o})
      {false, true, _} -> 1 + set_size(onto.by_s, s)
      {true, false, true} -> 10 + set_size(onto.by_p, p)
      {true, true, _} -> 1_000_000_000
    end
  end

  defp set_size(map, key), do: map |> Map.get(key, MapSet.new()) |> MapSet.size()

  defp candidates(onto, {s, p, o}) do
    case {var?(s), var?(p), var?(o)} do
      {false, false, _} -> for v <- Map.get(onto.by_sp, {s, p}, []), do: {s, p, v}
      {true, false, false} -> for v <- Map.get(onto.by_po, {p, o}, []), do: {v, p, o}
      {false, true, _} -> for {q, v} <- Map.get(onto.by_s, s, []), do: {s, q, v}
      {true, false, true} -> for {v, w} <- Map.get(onto.by_p, p, []), do: {v, p, w}
      {true, true, _} -> facts(onto)
    end
  end

  defp var?("?" <> _), do: true
  defp var?(_), do: false

  @doc """
  Why a fact holds: `{:asserted, triple, meta}`, or
  `{:derived, triple, rule_label, [proof]}` down to asserted facts.
  """
  def explain(onto, triple) do
    case {onto.asserted[triple], onto.derived[triple]} do
      {nil, nil} ->
        :unknown

      {nil, {rule_id, premises}} ->
        proofs = premises |> Enum.uniq() |> Enum.map(&explain(onto, &1))
        {:derived, triple, onto.rules[rule_id].label, proofs}

      {meta, _} ->
        {:asserted, triple, meta}
    end
  end

  @doc """
  Finds an entity by its id, by a `known_as` name, or ignoring case.
  Returns `{:ok, id}` or `{:error, close_matches}`.
  """
  def resolve(onto, name) do
    known = onto.by_p |> Map.get("known_as", []) |> Enum.to_list()
    entities = entities(onto)

    exact = if name in entities, do: [name], else: []
    alias_ = for {id, ^name} <- known, do: id

    loose =
      for id <- entities ++ [], String.downcase(id) == String.downcase(name), do: id

    case Enum.find([exact, alias_, loose], [], &(&1 != [])) |> Enum.uniq() do
      [id] -> {:ok, id}
      [] -> {:error, close(name, entities)}
      several -> {:error, several}
    end
  end

  @doc "Every entity: subjects, and the objects of relations."
  def entities(onto) do
    objects =
      for {p, pairs} <- onto.by_p, Schema.relation?(onto.schema, p), {_, o} <- pairs, do: o

    Enum.uniq(Map.keys(onto.by_s) ++ objects)
  end

  defp close(name, entities) do
    entities
    |> Enum.map(&{String.jaro_distance(String.downcase(name), String.downcase(&1)), &1})
    |> Enum.filter(&(elem(&1, 0) > 0.75))
    |> Enum.sort(:desc)
    |> Enum.take(5)
    |> Enum.map(&elem(&1, 1))
  end

  @doc "Runs all checks. See `RetexOntology.Validator`."
  defdelegate validate(onto), to: Validator, as: :run

  def show({s, p, o}), do: "#{s} #{p} #{show_value(o)}"

  def show_value(v) when is_binary(v),
    do: if(String.contains?(v, " "), do: inspect(v, printable_limit: :infinity), else: v)

  def show_value(v), do: to_string(v)

  # -- input -----------------------------------------------------------------

  defp triple({s, p, o}), do: {s, p, o}
  defp triple({s, p, o, _meta}), do: {s, p, o}
  defp with_meta({s, p, o}, meta), do: {{s, p, o}, meta}
  defp with_meta({s, p, o, own}, meta), do: {{s, p, o}, Map.merge(meta, own)}

  defp well_formed(facts) do
    bad =
      Enum.reject(facts, fn fact ->
        {s, p, o} = triple(fact)

        is_binary(s) and String.trim(s) != "" and is_binary(p) and
          (is_binary(o) or is_number(o) or is_boolean(o)) and not var?(s) and not var?(o)
      end)

    if bad == [],
      do: :ok,
      else: {:error, Enum.map(bad, &"not a usable fact: #{inspect(triple(&1))}")}
  end
end
