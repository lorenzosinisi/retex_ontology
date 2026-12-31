defmodule RetexOntology.CLI do
  @moduledoc "The `onto` command. Run `onto help`."

  alias RetexOntology.{Schema, Store, Tools}

  @skill Path.expand("../../skills/ontology", __DIR__)
  @skill_files ["SKILL.md", "references/modeling.md"]
  for file <- @skill_files, do: @external_resource(Path.join(@skill, file))
  @skill_contents for file <- @skill_files, do: {file, File.read!(Path.join(@skill, file))}

  @help """
  onto: a company or project ontology for AI agents, reasoned over with Retex

    onto init [NAME]                       create ./ontology
    onto skill [DIR]                       install the agent skill (default .claude/skills)
    onto mcp                               serve the ontology over MCP on stdio

    onto overview                          the model at a glance
    onto describe ENTITY                   everything about one entity
    onto query '["?s","tier","<=",1]' ...  all conditions must hold
    onto explain S P O                     why a fact holds
    onto what-if S P O [--remove]          consequences, without saving
    onto can ACTION TARGET [--as ACTOR] [--param k=v ...]
    onto validate                          all problems; exits 1 on errors

    onto assert S P O --source WHERE [--replace] [--accept-violations]
    onto retract S P O
    onto define '{"classes": {...}}'       change the model

  For several facts at once, give assert, retract, what-if and define a JSON object with
  the tool's arguments, or - to read it from stdin:

    onto assert '{"source": "README", "facts": [["checkout","is_a","Service"]]}'

  Uses ONTOLOGY_DIR, --dir, or the nearest ontology/ folder above the current one.
  """

  @switches [
    dir: :string,
    source: :string,
    as: :string,
    param: [:string, :keep],
    remove: :boolean,
    replace: :boolean,
    accept_violations: :boolean,
    limit: :integer
  ]

  def main(argv) do
    :io.setopts(:standard_io, encoding: :unicode)

    case OptionParser.parse(argv, strict: @switches) do
      {opts, args, []} -> command(args, opts)
      {_, _, [{flag, _} | _]} -> fail("unknown or incomplete option #{flag}")
    end
  end

  defp command([], _opts), do: IO.write(@help)
  defp command(["help" | _], _opts), do: IO.write(@help)

  defp command(["init" | name], opts) do
    dir = Path.expand(opts[:dir] || "ontology")

    case Store.init(dir, Enum.join(name, " ")) do
      {:ok, _} -> IO.puts("Created #{dir}. Next: onto skill, then ask your agent to fill it in.")
      {:error, errors} -> fail(errors)
    end
  end

  defp command(["skill" | rest], _opts) do
    target = Path.join(List.first(rest) || ".claude/skills", "ontology")

    for {file, text} <- @skill_contents do
      path = Path.join(target, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    IO.puts("Installed the skill in #{target}")
  end

  defp command(["mcp"], opts), do: opts |> open() |> RetexOntology.MCP.serve()

  defp command([name | rest], opts) do
    tool = String.replace(name, "-", "_")

    unless Enum.any?(Tools.list(), &(&1.name == tool)),
      do: fail("unknown command #{name}; see onto help")

    store = open(opts)
    {status, text, store} = Tools.call(store, tool, arguments(tool, rest, opts, store.onto))
    if status == :error, do: fail(text)
    IO.puts(text)

    if tool == "validate" and
         Enum.any?(RetexOntology.validate(store.onto), &(&1.severity == :error)),
       do: System.halt(1)
  end

  defp arguments(tool, ["-"], opts, onto),
    do: arguments(tool, [IO.read(:stdio, :eof)], opts, onto)

  defp arguments(tool, ["{" <> _ = json], _opts, _onto) when tool != "query", do: decode(json)
  defp arguments("describe", [entity], _opts, _onto), do: %{"entity" => entity}

  defp arguments("query", conditions, opts, _onto) when conditions != [] do
    where =
      case Enum.map(conditions, &decode/1) do
        [[first | _] = all] when is_list(first) -> all
        conditions -> conditions
      end

    put(%{"where" => where}, "limit", opts[:limit])
  end

  defp arguments("explain", [_, _, _] = fact, _opts, onto), do: %{"fact" => fact(fact, onto)}

  defp arguments("what_if", [_, _, _] = fact, opts, onto) do
    key = if opts[:remove], do: "remove", else: "add"
    put(%{key => [fact(fact, onto)]}, "replace", opts[:replace])
  end

  defp arguments("can", [action, target], opts, onto) do
    types = get_in(onto.schema, ["actions", action, "params"]) || %{}

    params =
      for text <- Keyword.get_values(opts, :param), into: %{} do
        case String.split(text, "=", parts: 2) do
          [k, v] -> {k, coerce(v, List.wrap(types[k]))}
          _ -> fail("--param needs name=value, got #{text}")
        end
      end

    put(%{"action" => action, "target" => target, "params" => params}, "actor", opts[:as])
  end

  defp arguments("assert", [_, _, _] = fact, opts, onto) do
    %{"facts" => [fact(fact, onto)]}
    |> put("source", opts[:source])
    |> put("replace", opts[:replace])
    |> put("accept_violations", opts[:accept_violations])
  end

  defp arguments("retract", [_, _, _] = fact, _opts, onto), do: %{"facts" => [fact(fact, onto)]}
  defp arguments(tool, [], _opts, _onto) when tool in ~w(overview validate), do: %{}

  defp arguments(tool, _args, _opts, _onto),
    do: fail("wrong arguments for #{tool}; see onto help")

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  # The shell only has strings; the model says which values are numbers or booleans.
  defp fact([s, p, o], onto) do
    range = (Schema.property(onto.schema, p) || %{})["range"]

    [
      s,
      p,
      coerce(
        o,
        if(is_map(range), do: Enum.map(range["enum"], &type_of/1), else: List.wrap(range))
      )
    ]
  end

  defp coerce(text, types) do
    cond do
      "boolean" in types and text in ["true", "false"] -> text == "true"
      "integer" in types or "number" in types -> number(text)
      true -> text
    end
  end

  defp number(text) do
    with {:int, :error} <- {:int, whole(Integer.parse(text))},
         {:float, :error} <- {:float, whole(Float.parse(text))} do
      text
    else
      {_, value} -> value
    end
  end

  defp whole({value, ""}), do: value
  defp whole(_), do: :error

  defp type_of(v) when is_number(v), do: "number"
  defp type_of(v) when is_boolean(v), do: "boolean"
  defp type_of(_), do: "string"

  defp decode(text) do
    case JSON.decode(text) do
      {:ok, value} -> value
      {:error, _} -> fail("not valid JSON: #{text}")
    end
  end

  defp open(opts) do
    with {:ok, dir} <- if(opts[:dir], do: {:ok, Path.expand(opts[:dir])}, else: Store.locate()),
         {:ok, store} <- Store.open(dir) do
      store
    else
      {:error, errors} -> fail(errors)
    end
  end

  @spec fail(String.t() | [String.t()]) :: no_return()
  defp fail(errors) do
    IO.puts(:stderr, errors |> List.wrap() |> Enum.join("\n"))
    System.halt(1)
  end
end
