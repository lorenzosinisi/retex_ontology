defmodule RetexOntology.Schema do
  @moduledoc """
  The model: classes, properties, rules and actions, as plain JSON-shaped maps.

  `check/1` finds mistakes in the model itself. `rules/1` compiles the class and
  property axioms, plus the custom rules, into rules for the Rete network.
  """

  alias RetexOntology.Pattern

  @sections ~w(classes properties rules actions)
  @builtin %{
    "is_a" => %{"description" => "The class an entity belongs to", "range" => "string"},
    "known_as" => %{
      "description" => "Another name or an id in another system, e.g. salesforce:0015g",
      "range" => "string"
    },
    "description" => %{"description" => "What this entity is", "range" => "string"}
  }
  @datatypes ~w(string number integer boolean date)
  @keys %{
    "schema" => ~w(name description) ++ @sections,
    "class" => ~w(description is_a disjoint_with source_of_truth),
    "property" =>
      ~w(description domain range required max inverse_of sub_property_of transitive symmetric source_of_truth),
    "rule" => ~w(id description if then violation severity),
    "action" => ~w(description on params who requires forbidden approval effects how)
  }

  def builtin, do: @builtin
  def sections, do: @sections

  def new(map \\ %{}) do
    Map.merge(
      %{"name" => "", "classes" => %{}, "properties" => %{}, "rules" => [], "actions" => %{}},
      map
    )
  end

  def property(schema, name), do: schema["properties"][name] || @builtin[name]

  @doc "Whether the property points at entities (rather than plain values)."
  def relation?(schema, name) do
    case property(schema, name) do
      nil -> false
      %{"range" => %{}} -> false
      p -> p |> Map.get("range") |> List.wrap() |> Enum.any?(&Map.has_key?(schema["classes"], &1))
    end
  end

  @doc "Merges a patch into the schema: by name, and by `id` for rules."
  def merge(schema, patch) do
    {remove, patch} = Map.pop(patch, "remove", %{})
    schema = Enum.reduce(remove, schema, &remove_section/2)

    Map.merge(schema, patch, fn
      "rules", old, new when is_list(new) ->
        ids = MapSet.new(new, &(is_map(&1) && &1["id"]))
        Enum.reject(old, &MapSet.member?(ids, &1["id"])) ++ new

      section, old, new when section in @sections and is_map(new) ->
        Map.merge(old, new)

      _key, _old, new ->
        new
    end)
  end

  defp remove_section({"rules", ids}, schema),
    do: Map.update!(schema, "rules", fn rules -> Enum.reject(rules, &(&1["id"] in ids)) end)

  defp remove_section({section, names}, schema) when section in @sections,
    do: Map.update!(schema, section, &Map.drop(&1, names))

  defp remove_section(_other, schema), do: schema

  @doc "Problems in the model, as a list of messages. Empty when it is sound."
  def check(schema) do
    case shape(schema) do
      [] ->
        key_errors(schema) ++
          class_errors(schema) ++
          property_errors(schema) ++ rule_errors(schema) ++ action_errors(schema)

      errors ->
        errors
    end
  end

  defp shape(schema) do
    maps =
      for s <- ~w(classes properties actions),
          not (is_map(schema[s]) and Enum.all?(schema[s], fn {_, v} -> is_map(v) end)),
          do: "\"#{s}\" must be an object of objects, keyed by name"

    rules =
      if is_list(schema["rules"]) and
           Enum.all?(schema["rules"], &(is_map(&1) and is_binary(&1["id"]))),
         do: [],
         else: ["\"rules\" must be a list of objects, each with a string \"id\""]

    maps ++ rules
  end

  defp key_errors(schema) do
    items =
      [{"schema", "schema", schema}] ++
        for({n, c} <- schema["classes"], do: {"class", n, c}) ++
        for({n, p} <- schema["properties"], do: {"property", n, p}) ++
        for(r <- schema["rules"], do: {"rule", r["id"], r}) ++
        for({n, a} <- schema["actions"], do: {"action", n, a})

    for {kind, name, map} <- items, key <- Map.keys(map) -- @keys[kind] do
      "#{kind} #{name}: unknown key \"#{key}\" (known: #{Enum.join(@keys[kind], ", ")})"
    end
  end

  defp class_errors(schema) do
    for {name, class} <- schema["classes"],
        key <- ~w(is_a disjoint_with),
        parent <- List.wrap(class[key]),
        not Map.has_key?(schema["classes"], parent),
        do: "class #{name}: #{key} refers to unknown class #{parent}"
  end

  defp property_errors(schema) do
    classes = schema["classes"]

    Enum.flat_map(schema["properties"], fn {name, prop} ->
      builtin = if @builtin[name], do: ["property #{name}: this name is built in"], else: []

      domain =
        for c <- List.wrap(prop["domain"]),
            not Map.has_key?(classes, c),
            do: "property #{name}: domain refers to unknown class #{c}"

      range =
        case prop["range"] do
          nil ->
            ["property #{name}: needs a \"range\": a class, a datatype or {\"enum\": [...]}"]

          %{"enum" => values} when is_list(values) ->
            []

          range ->
            for r <- List.wrap(range),
                not Map.has_key?(classes, r) and r not in @datatypes,
                do:
                  "property #{name}: range #{inspect(r)} is neither a class nor one of #{Enum.join(@datatypes, ", ")}"
        end

      refs =
        for key <- ~w(inverse_of sub_property_of),
            other <- List.wrap(prop[key]),
            is_nil(schema["properties"][other]),
            do: "property #{name}: #{key} refers to unknown property #{other}"

      entity_only =
        for key <- ~w(inverse_of transitive symmetric),
            prop[key],
            not relation?(schema, name),
            do: "property #{name}: #{key} only makes sense when the range is a class"

      max =
        if is_nil(prop["max"]) or (is_integer(prop["max"]) and prop["max"] > 0),
          do: [],
          else: ["property #{name}: max must be a positive integer"]

      builtin ++ domain ++ range ++ refs ++ entity_only ++ max
    end)
  end

  defp rule_errors(schema) do
    duplicates =
      for {id, n} <- Enum.frequencies_by(schema["rules"], & &1["id"]),
          n > 1,
          do: "rule #{id}: defined #{n} times"

    duplicates ++
      Enum.flat_map(schema["rules"], fn rule ->
        prefix("rule #{rule["id"]}", rule_error(schema, rule))
      end)
  end

  defp rule_error(schema, rule) do
    with {:ok, parsed} <- Pattern.parse(rule["if"]) do
      heads = rule["then"]
      bound = Pattern.vars(parsed)

      cond do
        parsed.patterns == [] ->
          ["\"if\" needs at least one condition that a fact can match"]

        Enum.any?(parsed.patterns, fn {_, p, _} -> variable?(p) end) ->
          ["the property can't be a variable in a rule (it can in a query)"]

        is_nil(heads) == is_nil(rule["violation"]) ->
          ["needs either \"then\" (derive facts) or \"violation\" (a message), not both"]

        rule["severity"] not in [nil, "error", "warning"] ->
          ["severity must be \"error\" or \"warning\""]

        heads && parsed.negated != [] ->
          [
            "\"not\" only works with \"violation\": a derived fact could later make its own condition false"
          ]

        heads && not triples?(heads) ->
          ["\"then\" must be a list of [subject, property, object]"]

        true ->
          unbound =
            for [s, _p, o] <- heads || [],
                "?" <> _ = v <- [s, o],
                v not in bound,
                do: "#{v} is used in \"then\" but never bound in \"if\""

          unbound ++
            guard_errors(parsed, bound) ++
            unknown_properties(schema, parsed) ++
            for(
              [_, p, _] <- heads || [],
              is_nil(property(schema, p)),
              do: "unknown property #{p}"
            )
      end
    else
      {:error, message} -> [message]
    end
  end

  defp action_errors(schema) do
    Enum.flat_map(schema["actions"], fn {name, action} ->
      prefix("action #{name}", action_error(schema, action))
    end)
  end

  defp action_error(schema, action) do
    params = action["params"] || %{}
    clauses = clauses(action["forbidden"]) ++ clauses(action["approval"])

    cond do
      not is_map(params) ->
        ["\"params\" must be an object of name to class or datatype"]

      not (action["effects"] == nil or triples?(action["effects"])) ->
        ["\"effects\" must be a list of [subject, property, object]"]

      not Enum.all?(clauses, &is_map/1) ->
        ["\"forbidden\" and \"approval\" must be lists of objects"]

      true ->
        known = MapSet.new(["?target", "?actor"] ++ Enum.map(Map.keys(params), &"?#{&1}"))

        on =
          for c <- List.wrap(action["on"]),
              not Map.has_key?(schema["classes"], c),
              do: "\"on\" refers to unknown class #{c}"

        types =
          for {p, t} <- params,
              not (t in @datatypes or Map.has_key?(schema["classes"], t)),
              do: "param #{p} has unknown type #{inspect(t)}"

        reasons =
          for(
            c <- clauses(action["forbidden"]),
            is_nil(c["because"]),
            do: "each \"forbidden\" entry needs \"because\""
          ) ++
            for(
              c <- clauses(action["approval"]),
              is_nil(c["from"]),
              do: "each \"approval\" entry needs \"from\""
            )

        conditions =
          [action["who"], action["requires"]] ++ Enum.map(clauses, & &1["if"])

        condition_errors =
          conditions
          |> Enum.reject(&is_nil/1)
          |> Enum.flat_map(fn conditions ->
            case Pattern.parse(conditions) do
              {:ok, parsed} ->
                unknown_properties(schema, parsed) ++
                  guard_errors(parsed, MapSet.union(known, Pattern.vars(parsed)))

              {:error, message} ->
                [message]
            end
          end)

        effects =
          for [s, p, o] <- action["effects"] || [],
              error <-
                [is_nil(property(schema, p)) && "unknown property #{p}"] ++
                  for("?" <> _ = v <- [s, o], v not in known, do: "effect uses unknown #{v}"),
              error,
              do: error

        on ++ types ++ reasons ++ condition_errors ++ effects
    end
  end

  @doc false
  def clauses(nil), do: []
  def clauses(list) when is_list(list), do: list
  def clauses(one), do: [one]

  defp unknown_properties(schema, parsed) do
    negated = Enum.map(parsed.negated, &elem(&1, 0))

    for {_, p, _} <- parsed.patterns ++ negated,
        not variable?(p),
        is_nil(property(schema, p)),
        uniq: true,
        do: "unknown property #{p}"
  end

  defp guard_errors(parsed, bound) do
    for {a, _, b} <- parsed.guards,
        "?" <> _ = v <- [a, b],
        v not in bound,
        do: "#{v} is compared but never bound"
  end

  defp prefix(label, messages), do: Enum.map(messages, &"#{label}: #{&1}")
  defp variable?(term), do: is_binary(term) and String.starts_with?(term, "?")

  defp triples?(list),
    do:
      is_list(list) and Enum.all?(list, &match?([s, p, _] when is_binary(s) and is_binary(p), &1))

  @doc "Every rule for the network: `%{id, label, patterns, guards, negated, heads, violation, severity}`."
  def rules(schema), do: axioms(schema) ++ Enum.map(schema["rules"], &custom/1)

  defp custom(rule) do
    {:ok, parsed} = Pattern.parse(rule["if"])

    Map.merge(parsed, %{
      id: rule["id"],
      label: "rule #{rule["id"]}",
      axiom?: false,
      heads: Enum.map(rule["then"] || [], &List.to_tuple/1),
      violation: rule["violation"],
      severity: rule["severity"] || "error"
    })
  end

  defp axioms(schema) do
    classes =
      for {name, class} <- schema["classes"], parent <- List.wrap(class["is_a"]) do
        axiom("every #{name} is a #{parent}", [{"?x", "is_a", name}], {"?x", "is_a", parent})
      end

    properties =
      Enum.flat_map(schema["properties"], fn {p, prop} ->
        inverse =
          for q <- List.wrap(prop["inverse_of"]), {a, b} <- [{p, q}, {q, p}] do
            axiom("#{b} is the inverse of #{a}", [{"?x", a, "?y"}], {"?y", b, "?x"})
          end

        sub =
          for q <- List.wrap(prop["sub_property_of"]) do
            axiom("#{p} implies #{q}", [{"?x", p, "?y"}], {"?x", q, "?y"})
          end

        symmetric =
          if prop["symmetric"],
            do: [axiom("#{p} goes both ways", [{"?x", p, "?y"}], {"?y", p, "?x"})],
            else: []

        transitive =
          if prop["transitive"],
            do: [
              axiom(
                "#{p} is transitive",
                [{"?x", p, "?y"}, {"?y", p, "?z"}],
                {"?x", p, "?z"}
              )
            ],
            else: []

        inverse ++ sub ++ symmetric ++ transitive
      end)

    Enum.uniq_by(classes ++ properties, & &1.id)
  end

  defp axiom(label, patterns, head) do
    %{
      id: {:axiom, label},
      label: label,
      axiom?: true,
      patterns: patterns,
      guards: [],
      negated: [],
      heads: [head],
      violation: nil,
      severity: nil
    }
  end

  @doc "A class and everything it inherits from."
  def ancestors(schema, class, seen \\ []) do
    if class in seen do
      seen
    else
      schema["classes"][class]["is_a"]
      |> List.wrap()
      |> Enum.reduce([class | seen], &ancestors(schema, &1, &2))
    end
  end
end
