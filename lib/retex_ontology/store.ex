defmodule RetexOntology.Store do
  @moduledoc """
  An ontology as two files that live in git and read well in a pull request:

      ontology/schema.json    classes, properties, rules, actions
      ontology/facts.jsonl    one asserted fact per line, with its source

  Inferred facts are never written.
  """

  alias RetexOntology.JSONFormat

  defstruct [:dir, :onto, :stamp]

  @doc "`ONTOLOGY_DIR`, or the nearest `ontology/schema.json` at or above `from`."
  def locate(from \\ File.cwd!()) do
    case System.get_env("ONTOLOGY_DIR") do
      dir when dir in [nil, ""] -> climb(Path.expand(from))
      dir -> {:ok, Path.expand(dir)}
    end
  end

  defp climb(path) do
    dir = Path.join(path, "ontology")

    cond do
      File.exists?(Path.join(dir, "schema.json")) ->
        {:ok, dir}

      Path.dirname(path) == path ->
        {:error, ["no ontology/schema.json here or above; run: onto init"]}

      true ->
        climb(Path.dirname(path))
    end
  end

  @doc "Creates an empty ontology. Never overwrites one."
  def init(dir, name) do
    if File.exists?(schema_path(dir)) do
      {:error, ["#{schema_path(dir)} already exists"]}
    else
      File.mkdir_p!(dir)
      write!(schema_path(dir), JSONFormat.pretty(RetexOntology.Schema.new(%{"name" => name})))
      unless File.exists?(facts_path(dir)), do: File.write!(facts_path(dir), "")
      open(dir)
    end
  end

  def open(dir) do
    with {:ok, schema_text} <- read(schema_path(dir)),
         {:ok, facts_text} <- read(facts_path(dir)),
         {:ok, schema} <- decode(schema_text, "schema.json"),
         {:ok, facts} <- decode_facts(facts_text),
         {:ok, onto} <- RetexOntology.new(schema),
         {:ok, onto} <- RetexOntology.assert(onto, facts) do
      {:ok, %__MODULE__{dir: dir, onto: onto, stamp: stamp(schema_text, facts_text)}}
    end
  end

  @doc "Reopens the store if someone else changed the files."
  def refresh(%__MODULE__{} = store) do
    with {:ok, a} <- read(schema_path(store.dir)), {:ok, b} <- read(facts_path(store.dir)) do
      if stamp(a, b) == store.stamp, do: {:ok, store}, else: open(store.dir)
    end
  end

  @doc "Appends facts (`{s, p, o, meta}`) and drops `remove`. `onto` is the resulting ontology."
  def save_facts(%__MODULE__{} = store, onto, add, remove) do
    path = facts_path(store.dir)
    lines = Enum.map(add, fn {s, p, o, meta} -> line({s, p, o}, meta) end)

    if remove == [] do
      existing = File.read!(path)
      glue = if existing == "" or String.ends_with?(existing, "\n"), do: "", else: "\n"
      File.write!(path, [glue | lines], [:append])
    else
      kept =
        for text <- path |> File.read!() |> String.split("\n", trim: true),
            {:ok, {s, p, o, _}} = decode_fact(text),
            {s, p, o} not in remove,
            do: [text, "\n"]

      write!(path, [kept | lines])
    end

    {:ok, restamp(%{store | onto: onto})}
  end

  def save_schema(%__MODULE__{} = store, onto) do
    write!(schema_path(store.dir), JSONFormat.pretty(onto.schema))
    {:ok, restamp(%{store | onto: onto})}
  end

  defp restamp(store) do
    {a, b} = {File.read!(schema_path(store.dir)), File.read!(facts_path(store.dir))}
    %{store | stamp: stamp(a, b)}
  end

  defp line({s, p, o}, meta) do
    extra = for {k, v} <- Enum.sort(meta), do: {k, v}
    JSONFormat.inline_object([{"s", s}, {"p", p}, {"o", o} | extra]) <> "\n"
  end

  defp decode_facts(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _} -> String.trim(line) == "" end)
    |> Enum.reduce({[], []}, fn {line, n}, {facts, errors} ->
      case decode_fact(line) do
        {:ok, fact} -> {[fact | facts], errors}
        :error -> {facts, ["facts.jsonl line #{n}: expected {\"s\":…,\"p\":…,\"o\":…}" | errors]}
      end
    end)
    |> case do
      {facts, []} -> {:ok, Enum.reverse(facts)}
      {_, errors} -> {:error, Enum.reverse(errors)}
    end
  end

  defp decode_fact(line) do
    case JSON.decode(line) do
      {:ok, %{"s" => s, "p" => p, "o" => o} = map} -> {:ok, {s, p, o, Map.drop(map, ~w(s p o))}}
      _ -> :error
    end
  end

  defp decode(text, name) do
    case JSON.decode(text) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, ["#{name} is not a valid JSON object"]}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, ["can't read #{path}: #{:file.format_error(reason)}"]}
    end
  end

  # Rename is atomic, so a reader never sees half a file.
  defp write!(path, data) do
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(tmp, data)
    File.rename!(tmp, path)
  end

  defp stamp(a, b), do: :erlang.md5([a, 0, b])
  defp schema_path(dir), do: Path.join(dir, "schema.json")
  defp facts_path(dir), do: Path.join(dir, "facts.jsonl")
end
