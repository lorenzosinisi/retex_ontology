defmodule RetexOntology.Tools do
  @moduledoc """
  The operations agents use. The MCP server and the CLI both go through `call/3`, so
  they behave the same.
  """

  alias RetexOntology, as: O
  alias RetexOntology.{Action, Schema, Store, Validator}

  @fact %{
    "type" => "array",
    "description" =>
      "[subject, property, object], e.g. [\"checkout\", \"depends_on\", \"payments\"]",
    "minItems" => 3,
    "maxItems" => 3,
    "items" => %{"type" => ["string", "number", "boolean"]}
  }
  @facts %{"type" => "array", "items" => @fact, "minItems" => 1}
  @conditions %{
    "type" => "array",
    "minItems" => 1,
    "items" => %{"type" => "array", "items" => %{"type" => ["string", "number", "boolean"]}},
    "description" =>
      "All must hold. [\"?s\",\"depends_on\",\"?d\"] | [\"?s\",\"tier\",\"<=\",1] | " <>
        "[\"?a\",\"!=\",\"?b\"] | [\"not\",\"?s\",\"owned_by\",\"_\"]. " <>
        "?x is a variable, _ is anything."
  }

  @tools [
    {"overview",
     "The company or project model: classes, properties, rules, actions, and open problems. " <>
       "Read this first, and use its names exactly.", %{}, [], true},
    {"describe",
     "Everything known about one entity, incoming and outgoing, marking what was inferred. " <>
       "Also finds an entity by an id from another system (known_as).",
     %{"entity" => %{"type" => "string"}}, ["entity"], true},
    {"query", "Find entities and values matching a set of conditions, including inferred facts.",
     %{"where" => @conditions, "limit" => %{"type" => "integer", "minimum" => 1}}, ["where"],
     true},
    {"explain", "Why a fact holds: the chain of rules and facts, down to their sources.",
     %{"fact" => @fact}, ["fact"], true},
    {"what_if",
     "Consequences of a change without making it: new and lost facts, new and solved problems.",
     %{
       "add" => %{@facts | "minItems" => 0},
       "remove" => %{@facts | "minItems" => 0},
       "replace" => %{
         "type" => "boolean",
         "description" => "Let added values replace the current ones for single-value properties"
       }
     }, [], true},
    {"can",
     "Whether an actor may take an action on a target: ALLOWED, NEEDS APPROVAL or DENIED, with " <>
       "reasons and effects. Call it before acting. It does not perform the action.",
     %{
       "action" => %{"type" => "string"},
       "target" => %{"type" => "string"},
       "actor" => %{"type" => "string", "description" => "Entity on whose behalf you act"},
       "params" => %{"type" => "object"}
     }, ["action", "target"], true},
    {"validate", "All problems: facts that don't fit the model, broken rules, missing facts.",
     %{}, [], true},
    {"assert",
     "Record facts. Give each new entity an is_a in the same call. Refused if they don't fit the model.",
     %{
       "facts" => @facts,
       "source" => %{
         "type" => "string",
         "description" => "Where this comes from: a file and line, a URL, or who said it"
       },
       "replace" => %{
         "type" => "boolean",
         "description" => "Replace the current value of single-value properties"
       },
       "accept_violations" => %{
         "type" => "boolean",
         "description" =>
           "Record facts that are true but break a rule. Only after the user has agreed."
       }
     }, ["facts", "source"], false},
    {"retract", "Remove asserted facts, and what was inferred only from them.",
     %{"facts" => @facts}, ["facts"], false},
    {"define",
     "Change the model. Merges by name (rules by id): an entry you send replaces the whole old " <>
       "entry. Use remove: {\"classes\": [\"Old\"]} to delete.",
     %{
       "classes" => %{"type" => "object"},
       "properties" => %{"type" => "object"},
       "rules" => %{"type" => "array", "items" => %{"type" => "object"}},
       "actions" => %{"type" => "object"},
       "remove" => %{"type" => "object"},
       "name" => %{"type" => "string"},
       "description" => %{"type" => "string"}
     }, [], false}
  ]

  @doc "Tool definitions as `%{name:, description:, input:, required:, read_only:}`."
  def list do
    for {name, description, properties, required, read_only} <- @tools do
      %{
        name: name,
        description: description,
        input: %{
          "type" => "object",
          "properties" => properties,
          "required" => required,
          "additionalProperties" => false
        },
        read_only: read_only
      }
    end
  end

  @doc "Runs a tool. Returns `{:ok | :error, text, store}`."
  def call(%Store{} = store, name, args) do
    with {:ok, tool} <- find(name),
         :ok <- check_args(tool, args),
         {:ok, store} <- Store.refresh(store) do
      case run(name, args, store) do
        {:ok, text, store} -> {:ok, text, store}
        {:ok, text} -> {:ok, text, store}
        {:error, title, errors} -> {:error, title <> "\n" <> bullets(errors), store}
        {:error, errors} -> {:error, bullets(errors), store}
      end
    else
      {:error, errors} -> {:error, bullets(errors), store}
    end
  end

  defp find(name) do
    case Enum.find(list(), &(&1.name == name)) do
      nil -> {:error, "unknown tool #{name}"}
      tool -> {:ok, tool}
    end
  end

  defp check_args(tool, args) when is_map(args) do
    properties = tool.input["properties"]
    missing = for k <- tool.input["required"], is_nil(args[k]), do: "missing argument #{k}"
    unknown = for k <- Map.keys(args) -- Map.keys(properties), do: "unknown argument #{k}"

    wrong =
      for {k, v} <- args,
          type = properties[k]["type"],
          not type?(type, v),
          do: "#{k} must be of type #{type}"

    not_facts =
      for k <- ~w(facts add remove),
          is_list(args[k]) and tool.name != "define",
          f <- args[k],
          not match?([_, _, _], f),
          do: "#{k}: #{inspect(f)} is not [subject, property, object]"

    fact =
      if tool.name == "explain" and not match?([_, _, _], args["fact"]),
        do: ["fact must be [subject, property, object]"],
        else: []

    case missing ++ unknown ++ wrong ++ not_facts ++ fact do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp check_args(_tool, _args), do: {:error, "arguments must be an object"}

  defp type?("string", v), do: is_binary(v)
  defp type?("integer", v), do: is_integer(v) and v > 0
  defp type?("boolean", v), do: is_boolean(v)
  defp type?("array", v), do: is_list(v)
  defp type?("object", v), do: is_map(v)

  # -- reading ---------------------------------------------------------------

  defp run("overview", _args, %{onto: onto}) do
    s = onto.schema
    title = if s["name"] in [nil, ""], do: "Ontology", else: s["name"]

    classes =
      for {name, c} <- Enum.sort(s["classes"]) do
        parents = if c["is_a"], do: " (a #{Enum.join(List.wrap(c["is_a"]), ", ")})", else: ""
        count = length(O.subjects(onto, "is_a", name))
        "- #{name}#{parents}: #{count} known#{note(c)}"
      end

    properties =
      for {name, p} <- Enum.sort(Map.merge(Schema.builtin(), s["properties"])) do
        flags =
          for(k <- ~w(required transitive symmetric), p[k], do: k) ++
            for(
              k <- ~w(max inverse_of sub_property_of),
              p[k],
              do: "#{k} #{Enum.join(List.wrap(p[k]), ", ")}"
            )

        flags = if flags == [], do: "", else: " [#{Enum.join(flags, "; ")}]"
        "- #{name}: #{domain(p)} -> #{range(p["range"])}#{flags}#{note(p)}"
      end

    rules =
      for r <- s["rules"] do
        what = if r["violation"], do: r["severity"] || "error", else: "derives"
        "- #{r["id"]} (#{what}): #{r["description"] || r["violation"] || JSON.encode!(r["then"])}"
      end

    actions =
      for {name, a} <- Enum.sort(s["actions"]) do
        params = for {k, t} <- Enum.sort(a["params"] || %{}), do: "#{k}: #{t}"
        params = if params == [], do: "", else: " with #{Enum.join(params, ", ")}"
        "- #{name} on #{Enum.join(List.wrap(a["on"] || "anything"), " or ")}#{params}#{note(a)}"
      end

    problems = Validator.run(onto)
    errors = Enum.count(problems, &(&1.severity == :error))

    {:ok,
     join([
       "# #{title}",
       s["description"],
       "#{map_size(onto.asserted)} facts recorded, #{map_size(onto.derived)} inferred. " <>
         "#{errors} errors, #{length(problems) - errors} warnings#{if problems != [], do: " (see validate)"}.",
       section("Classes", classes),
       section("Properties", properties),
       section("Rules", rules),
       section("Actions (check with can before acting)", actions)
     ])}
  end

  defp run("describe", %{"entity" => name}, %{onto: onto}) do
    case O.resolve(onto, name) do
      {:ok, id} ->
        mark = fn t -> if Map.has_key?(onto.asserted, t), do: "", else: "  (inferred)" end

        out = for {p, o} <- O.about(onto, id), do: "- #{p} #{O.show_value(o)}#{mark.({id, p, o})}"

        incoming =
          for {p, pairs} <- Enum.sort(onto.by_p),
              Schema.relation?(onto.schema, p),
              {s, ^id} <- Enum.sort(pairs),
              do: "- #{s} #{p}#{mark.({s, p, id})}"

        types = O.objects(onto, id, "is_a")

        actions =
          for {a, spec} <- Enum.sort(onto.schema["actions"]),
              on = List.wrap(spec["on"]),
              on == [] or Enum.any?(on, &(&1 in types)),
              do: "- #{a}"

        {:ok,
         join([
           "# #{id}",
           Enum.join(out, "\n"),
           section("Pointing at #{id}", incoming),
           section("Actions defined for it", actions)
         ])}

      {:error, []} ->
        {:error, "nothing known about #{name}"}

      {:error, close} ->
        {:error, "nothing known about #{name}. Did you mean: #{Enum.join(close, ", ")}?"}
    end
  end

  defp run("query", %{"where" => where} = args, %{onto: onto}) do
    with {:ok, parsed} <- RetexOntology.Pattern.parse(where),
         :ok <- known_properties(onto, parsed),
         {:ok, results} <- O.query(onto, where) do
      limit = args["limit"] || 100

      cond do
        results == [] ->
          {:ok,
           "No matches. The ontology only knows what was recorded, so this may be a gap, not a no."}

        results == [%{}] ->
          {:ok, "Yes, that holds."}

        true ->
          lines =
            for b <- Enum.take(results, limit),
                do:
                  "- " <>
                    Enum.map_join(Enum.sort(b), ", ", fn {k, v} -> "#{k} = #{O.show_value(v)}" end)

          more = if length(results) > limit, do: " (showing #{limit})", else: ""

          {:ok,
           "#{count(length(results), "match", "matches")}#{more}\n" <> Enum.join(lines, "\n")}
      end
    end
  end

  defp run("explain", %{"fact" => [s, p, o]}, %{onto: onto}) do
    case O.explain(onto, {s, p, o}) do
      :unknown -> {:error, "#{O.show({s, p, o})} is not known: neither recorded nor inferred"}
      proof -> {:ok, proof |> proof(0) |> Enum.join("\n")}
    end
  end

  defp run("what_if", args, %{onto: onto}) do
    if (args["add"] || []) == [] and (args["remove"] || []) == [] do
      {:error, "say what to add or remove"}
    else
      with {:ok, diff} <-
             O.what_if(onto, triples(args["add"]),
               remove: triples(args["remove"]),
               replace: args["replace"] == true
             ) do
        {:ok, "Nothing was saved. This would happen:\n" <> diff_text(diff)}
      end
    end
  end

  defp run("can", %{"action" => action, "target" => target} = args, %{onto: onto}) do
    target = with {:ok, id} <- O.resolve(onto, target), do: id, else: (_ -> target)
    opts = [actor: args["actor"], params: args["params"] || %{}]

    with {:ok, r} <- Action.check(onto, action, target, opts) do
      head =
        case r.verdict do
          :allowed -> "ALLOWED"
          :needs_approval -> "NEEDS APPROVAL from #{Enum.join(Enum.uniq(r.approvals), " and ")}"
          :denied -> "DENIED"
        end

      {:ok,
       join([
         "#{head}: #{action} #{target}#{if args["actor"], do: " by #{args["actor"]}"}",
         r.reasons != [] && Enum.map_join(r.reasons, "\n", &"- #{&1}"),
         r.verdict != :denied && r.how && "How: #{r.how}",
         r.verdict != :denied && r.diff && "Effects:\n" <> diff_text(r.diff),
         r.verdict != :denied && r.effects != [] &&
           "Nothing was done or saved. After performing it, record the effects with assert (replace: true)."
       ])}
    end
  end

  defp run("validate", _args, %{onto: onto}) do
    case Validator.run(onto) do
      [] -> {:ok, "No problems."}
      problems -> {:ok, Enum.map_join(problems, "\n", &problem/1)}
    end
  end

  # -- writing ---------------------------------------------------------------

  defp run("assert", %{"facts" => facts, "source" => source} = args, %{onto: onto} = store) do
    replace = args["replace"] == true
    new = facts |> triples() |> Enum.uniq() |> Enum.reject(&Map.has_key?(onto.asserted, &1))
    replaced = if replace, do: O.replaced_by(onto, new), else: []
    meta = %{"source" => source, "at" => Date.to_iso8601(Date.utc_today())}

    with {:ok, diff} <- O.what_if(onto, new, replace: replace, meta: meta) do
      errors = Enum.filter(diff.new_problems, &(&1.severity == :error))

      blocking =
        if args["accept_violations"], do: Enum.filter(errors, &(&1.kind == :model)), else: errors

      cond do
        new == [] ->
          {:ok, "Already recorded, nothing changed."}

        blocking != [] ->
          hint =
            if Enum.any?(blocking, &(&1.kind == :model)),
              do: "Nothing was saved. These facts don't fit the model:",
              else:
                "Nothing was saved. If this is true anyway, ask the user, then repeat with accept_violations:"

          {:error, hint, Enum.map(blocking, & &1.message)}

        true ->
          {:ok, store} =
            Store.save_facts(
              store,
              diff.ontology,
              Enum.map(new, &Tuple.insert_at(&1, 3, meta)),
              replaced
            )

          {:ok, "Saved #{count(length(new), "fact", "facts")}.\n" <> diff_text(diff, new), store}
      end
    end
  end

  defp run("retract", %{"facts" => facts}, %{onto: onto} = store) do
    remove = facts |> triples() |> Enum.uniq()

    with {:ok, next} <- O.retract(onto, remove) do
      {:ok, store} = Store.save_facts(store, next, [], remove)

      {:ok,
       "Removed #{count(length(remove), "fact", "facts")}.\n" <> diff_text(O.diff(onto, next)),
       store}
    end
  end

  defp run("define", args, _store) when args == %{}, do: {:error, "nothing to define"}

  defp run("define", args, %{onto: onto} = store) do
    schema = Schema.merge(onto.schema, args)

    with {:ok, next} <- O.with_schema(onto, schema) do
      {:ok, store} = Store.save_schema(store, next)
      {:ok, "Model saved.\n" <> diff_text(O.diff(onto, next)), store}
    end
  end

  # -- text ------------------------------------------------------------------

  defp triples(nil), do: []
  defp triples(list), do: Enum.map(list, &List.to_tuple/1)

  defp known_properties(onto, parsed) do
    used = parsed.patterns ++ Enum.map(parsed.negated, &elem(&1, 0))

    case for {_, p, _} <- used,
             not String.starts_with?(p, "?"),
             is_nil(Schema.property(onto.schema, p)),
             uniq: true,
             do: p do
      [] ->
        :ok

      unknown ->
        known = Map.keys(Schema.builtin()) ++ Map.keys(onto.schema["properties"])

        {:error,
         "unknown property #{Enum.join(unknown, ", ")}; known: #{known |> Enum.sort() |> Enum.join(", ")}"}
    end
  end

  defp proof({:asserted, t, meta}, depth) do
    source = if meta["source"], do: "source: #{meta["source"]}", else: "no source given"
    at = if meta["at"], do: ", #{meta["at"]}", else: ""
    ["#{indent(depth)}#{O.show(t)}  [recorded; #{source}#{at}]"]
  end

  defp proof({:derived, t, label, premises}, depth) do
    [
      "#{indent(depth)}#{O.show(t)}  because #{label}:"
      | Enum.flat_map(premises, &proof(&1, depth + 1))
    ]
  end

  defp indent(0), do: ""
  defp indent(n), do: String.duplicate("  ", n - 1) <> "- "

  defp diff_text(diff, already_said \\ []) do
    # What was asked for is known to the caller; what follows from it is the news.
    inferred = Enum.filter(diff.added, &Map.has_key?(diff.ontology.derived, &1))
    asserted = (diff.added -- inferred) -- already_said

    text =
      join([
        group("Recorded", Enum.map(asserted, &O.show/1)),
        group("Newly inferred", Enum.map(inferred, &O.show/1)),
        group("No longer true", Enum.map(diff.removed, &O.show/1)),
        group("New problems", Enum.map(diff.new_problems, &problem/1)),
        group("Solved", Enum.map(diff.solved_problems, &problem/1))
      ])

    if text == "", do: "No further consequences.", else: text
  end

  @max_lines 60
  defp group(_title, []), do: nil

  defp group(title, items) do
    rest = length(items) - @max_lines
    more = if rest > 0, do: "\n- and #{rest} more", else: ""
    "#{title}:\n" <> (items |> Enum.take(@max_lines) |> Enum.map_join("\n", &"- #{&1}")) <> more
  end

  defp problem(%{severity: severity, message: message}), do: "#{severity}: #{message}"
  defp section(_title, []), do: nil
  defp section(title, lines), do: "## #{title}\n" <> Enum.join(lines, "\n")
  defp bullets(text) when is_binary(text), do: text
  defp bullets([text]), do: text
  defp bullets(list), do: Enum.map_join(list, "\n", &"- #{&1}")
  defp join(parts), do: parts |> Enum.reject(&(&1 in [nil, false, ""])) |> Enum.join("\n\n")
  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"

  defp note(map) do
    text = if map["description"], do: ". #{map["description"]}", else: ""

    if map["source_of_truth"],
      do: "#{text} (source of truth: #{map["source_of_truth"]})",
      else: text
  end

  defp domain(%{"domain" => d}), do: d |> List.wrap() |> Enum.join(" or ")
  defp domain(_), do: "anything"
  defp range(%{"enum" => values}), do: "one of #{Enum.join(values, ", ")}"
  defp range(r), do: r |> List.wrap() |> Enum.join(" or ")
end
