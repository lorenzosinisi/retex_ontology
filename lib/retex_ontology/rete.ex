defmodule RetexOntology.Rete do
  @moduledoc """
  Ontology rules on a Retex network.

  This uses Retex's graph, working memory elements (`Retex.Wme`), traversal and the
  `Retex.Protocol.Activation` protocol, and adds four node types of its own:

      Root -> Relation -> Pattern -> Join -> Production

  Why not `Retex.add_production/2`? Up to 0.1.11 the production node merges the
  bindings of every token that reaches it into a single map, and variable bindings
  can leak between sibling branches. With one entity per type that is invisible, but
  a join across entities (`?p team ?t`, `?t owner ?o`) loses matches. An ontology
  needs every match, so here each `Join` keeps an indexed memory per side and passes
  on only the new tokens.
  """

  alias Retex.{Token, Wme}

  defmodule Relation do
    @moduledoc "Passes facts that use one property."
    defstruct [:id, :property]
  end

  defmodule Pattern do
    @moduledoc "Matches subject and object, and binds their variables."
    defstruct [:id, :property, :subject, :object]
  end

  defmodule Join do
    @moduledoc "Hash join of two inputs on the variables they share."
    defstruct [:id, :left, :right, :on]
  end

  defmodule Production do
    @moduledoc "End of a rule. Puts one `{rule_id, bindings, premises}` on the agenda per match."
    defstruct [:id, :rule, :guards]
  end

  @doc "An empty network."
  def new, do: %{Retex.new() | tokens: %{}}

  @doc """
  Adds a rule. `patterns` are `{subject, property, object}` where strings starting
  with `?` are variables; `guards` are `{left, operator, right}`.
  """
  def add_rule(%Retex{} = net, rule_id, patterns, guards) do
    {net, nodes} =
      patterns
      |> Enum.uniq()
      |> connect_order()
      |> Enum.reduce({net, []}, fn pattern, {net, nodes} ->
        {net, node} = add_pattern(net, pattern)
        {net, [{node, vars(pattern)} | nodes]}
      end)

    [first | rest] = Enum.reverse(nodes)
    {net, {last, _vars}} = Enum.reduce(rest, {net, first}, &add_join/2)

    production = %Production{
      id: Retex.hash({:production, rule_id}),
      rule: rule_id,
      guards: guards
    }

    edge(net, last, production)
  end

  @doc "Adds a fact and returns `{network, matches}` with only the matches this fact completed."
  def add_fact(%Retex{} = net, {s, p, o}) do
    net = Retex.add_wme(net, Wme.new(s, p, o))
    {%{net | agenda: []}, Enum.reverse(net.agenda)}
  end

  defp add_pattern(net, {s, p, o}) do
    relation = %Relation{id: Retex.hash({:relation, p}), property: p}
    pattern = %Pattern{id: Retex.hash({:pattern, s, p, o}), property: p, subject: s, object: o}
    {net |> edge(Retex.root_vertex(), relation) |> edge(relation, pattern), pattern}
  end

  defp add_join({right, right_vars}, {net, {left, left_vars}}) do
    on = left_vars |> MapSet.intersection(right_vars) |> Enum.sort()
    id = Retex.hash({:join, left.id, right.id})
    join = %Join{id: id, left: left.id, right: right.id, on: on}
    net = net |> edge(left, join) |> edge(right, join)
    {net, {join, MapSet.union(left_vars, right_vars)}}
  end

  defp edge(net, from, to) do
    %{net | graph: net.graph |> Graph.add_vertex(to) |> Graph.add_edge(from, to)}
  end

  # Keep each pattern next to one it shares a variable with, to avoid cross products.
  defp connect_order([first | rest]), do: [first | connect_order(rest, vars(first))]

  defp connect_order([], _bound), do: []

  defp connect_order(rest, bound) do
    next = Enum.find(rest, hd(rest), &(not MapSet.disjoint?(vars(&1), bound)))
    [next | connect_order(List.delete(rest, next), MapSet.union(bound, vars(next)))]
  end

  defp vars({s, _p, o}), do: MapSet.new(for "?" <> _ = v <- [s, o], do: v)

  @doc false
  def bind(bindings, "?" <> _ = var, value) do
    case bindings do
      %{^var => bound} -> if bound == value, do: {:ok, bindings}, else: :error
      _ -> {:ok, Map.put(bindings, var, value)}
    end
  end

  def bind(bindings, term, value), do: if(term == value, do: {:ok, bindings}, else: :error)

  @doc "Evaluates a guard. Values that can't be compared never pass an ordering test."
  def guard?({left, op, right}, bindings) do
    compare(op, Map.get(bindings, left, left), Map.get(bindings, right, right))
  end

  defp compare("=", a, b), do: a == b
  defp compare("!=", a, b), do: a != b

  defp compare(op, a, b)
       when (is_number(a) and is_number(b)) or (is_binary(a) and is_binary(b)) do
    case op do
      "<" -> a < b
      "<=" -> a <= b
      ">" -> a > b
      ">=" -> a >= b
    end
  end

  defp compare(_op, _a, _b), do: false

  defimpl Retex.Protocol.Activation, for: Relation do
    def activate(%{property: p} = node, net, %{attribute: p} = wme, bindings, _tokens),
      do: Retex.propagate_activations(net, node, wme, bindings)

    def activate(_node, net, _wme, bindings, _tokens), do: {net, bindings}
    def active?(_node, _net), do: true
  end

  defimpl Retex.Protocol.Activation, for: Pattern do
    alias RetexOntology.Rete

    def activate(node, net, wme, bindings, _tokens) do
      with {:ok, found} <- Rete.bind(%{}, node.subject, wme.identifier),
           {:ok, found} <- Rete.bind(found, node.object, wme.value) do
        token = %Token{node: node.id, bindings: found, wmem: [wme]}
        {net, _} = Retex.propagate_activations(net, node, wme, bindings, [token])
        {net, bindings}
      else
        :error -> {net, bindings}
      end
    end

    def active?(_node, _net), do: true
  end

  defimpl Retex.Protocol.Activation, for: Join do
    def activate(node, net, wme, bindings, [%Token{node: from} | _] = tokens) do
      {mine, other} = if from == node.left, do: {:left, :right}, else: {:right, :left}
      opposite = Map.get(net.tokens, {node.id, other}, %{})

      memory =
        Enum.reduce(tokens, Map.get(net.tokens, {node.id, mine}, %{}), fn token, memory ->
          Map.update(memory, key(node, token), [token], &[token | &1])
        end)

      net = %{net | tokens: Map.put(net.tokens, {node.id, mine}, memory)}

      joined =
        for token <- tokens, match <- Map.get(opposite, key(node, token), []) do
          {left, right} = if mine == :left, do: {token, match}, else: {match, token}

          %Token{
            node: node.id,
            bindings: Map.merge(left.bindings, right.bindings),
            wmem: left.wmem ++ right.wmem
          }
        end

      case joined do
        [] ->
          {net, bindings}

        joined ->
          {net, _} = Retex.propagate_activations(net, node, wme, bindings, joined)
          {net, bindings}
      end
    end

    def active?(node, net), do: Map.has_key?(net.tokens, {node.id, :left})

    defp key(node, token), do: Enum.map(node.on, &Map.fetch!(token.bindings, &1))
  end

  defimpl Retex.Protocol.Activation, for: Production do
    alias RetexOntology.Rete

    def activate(node, net, _wme, bindings, tokens) do
      matches =
        for token <- tokens, Enum.all?(node.guards, &Rete.guard?(&1, token.bindings)) do
          {node.rule, token.bindings,
           Enum.map(token.wmem, &{&1.identifier, &1.attribute, &1.value})}
        end

      {%{net | agenda: Enum.reverse(matches, net.agenda)}, bindings}
    end

    def active?(_node, _net), do: true
  end
end
