defmodule RetexOntology.Action do
  @moduledoc """
  Decides whether an action from the schema may be taken. It never performs one.

      "rollback" => %{
        "on" => "Service",                        # what ?target must be
        "params" => %{"to" => "string"},          # available as ?to
        "who" => [["?actor", "member_of", "?t"], ["?target", "owned_by", "?t"]],
        "requires" => [["?target", "status", "live"]],
        "forbidden" => [%{"if" => [...], "because" => "..."}],
        "approval" => [%{"if" => [...], "from" => "the on-call lead"}],
        "effects" => [["?target", "version", "?to"]],
        "how" => "run bin/rollback ?target ?to"
      }

  Effects are simulated, and an effect that would break the model or a rule denies the
  action. The verdict is only as good as the `actor` you pass, so take it from your
  authentication, not from the model's own text.
  """

  alias RetexOntology, as: O
  alias RetexOntology.{Pattern, Schema, Validator}

  @doc "Returns `{:ok, %{verdict:, reasons:, approvals:, how:, effects:, diff:}}`."
  def check(onto, name, target, opts \\ []) do
    actor = opts[:actor]
    params = opts[:params] || %{}

    with {:ok, action} <- fetch(onto, name) do
      bindings =
        Map.new(params, fn {k, v} -> {"?#{k}", v} end)
        |> Map.put("?target", target)
        |> then(&if(actor, do: Map.put(&1, "?actor", actor), else: &1))

      case inputs(onto, action, target, params) do
        [] -> {:ok, judge(onto, action, bindings, actor)}
        reasons -> {:ok, verdict(:denied, reasons, action, bindings)}
      end
    end
  end

  defp fetch(onto, name) do
    case onto.schema["actions"] do
      %{^name => action} ->
        {:ok, action}

      actions ->
        {:error, "unknown action #{name}; known: #{actions |> Map.keys() |> Enum.join(", ")}"}
    end
  end

  defp inputs(onto, action, target, params) do
    declared = action["params"] || %{}
    on = List.wrap(action["on"])
    types = O.objects(onto, target, "is_a")

    target_error =
      cond do
        types == [] ->
          ["#{target} is not in the ontology"]

        on != [] and not Enum.any?(on, &(&1 in types)) ->
          ["#{target} is not a #{Enum.join(on, " or ")}"]

        true ->
          []
      end

    missing =
      for p <- Map.keys(declared) -- Map.keys(params), do: "missing param #{p} (#{declared[p]})"

    extra = for p <- Map.keys(params) -- Map.keys(declared), do: "unknown param #{p}"

    wrong =
      for {p, v} <- params,
          type = declared[p],
          not (Validator.datatype?(type, v) or O.fact?(onto, {v, "is_a", type})),
          do: "param #{p}: #{inspect(v)} is not a #{type}"

    target_error ++ missing ++ extra ++ wrong
  end

  defp judge(onto, action, bindings, actor) do
    who =
      cond do
        is_nil(action["who"]) -> []
        is_nil(actor) -> ["this action is restricted, so say who is acting"]
        holds?(onto, action["who"], bindings) -> []
        true -> ["#{actor} is not allowed: needs #{conditions(action["who"], bindings)}"]
      end

    requires =
      if is_nil(action["requires"]) or holds?(onto, action["requires"], bindings),
        do: [],
        else: ["not met: #{conditions(action["requires"], bindings)}"]

    forbidden =
      for clause <- Schema.clauses(action["forbidden"]),
          applies?(onto, clause, bindings),
          do: Pattern.fill(clause["because"], bindings)

    approvals =
      for clause <- Schema.clauses(action["approval"]),
          applies?(onto, clause, bindings),
          do: Pattern.fill(clause["from"], bindings)

    effects = for [s, p, o] <- action["effects"] || [], do: Pattern.fill({s, p, o}, bindings)
    unbound = Enum.any?(effects, fn {s, _, o} -> unbound?(s) or unbound?(o) end)

    {diff, broken} =
      cond do
        effects == [] ->
          {nil, []}

        unbound ->
          {nil, ["the effects need an actor"]}

        true ->
          case O.what_if(onto, effects, replace: true) do
            {:ok, diff} ->
              {diff,
               for(
                 %{severity: :error} = p <- diff.new_problems,
                 do: "it would cause: #{p.message}"
               )}

            {:error, errors} ->
              {nil, errors}
          end
      end

    reasons = who ++ requires ++ forbidden ++ broken

    status =
      cond do
        reasons != [] -> :denied
        approvals != [] -> :needs_approval
        true -> :allowed
      end

    %{
      verdict(status, reasons, action, bindings)
      | approvals: approvals,
        effects: effects,
        diff: diff
    }
  end

  defp verdict(status, reasons, action, bindings) do
    %{
      verdict: status,
      reasons: reasons,
      approvals: [],
      how: action["how"] && Pattern.fill(action["how"], bindings),
      effects: [],
      diff: nil
    }
  end

  defp applies?(_onto, %{"if" => nil}, _bindings), do: true
  defp applies?(onto, %{"if" => conditions}, bindings), do: holds?(onto, conditions, bindings)
  defp applies?(_onto, _always, _bindings), do: true

  defp holds?(onto, conditions, bindings) do
    {:ok, results} = O.query(onto, conditions, bindings)
    results != []
  end

  defp unbound?("?" <> _), do: true
  defp unbound?(_), do: false

  defp conditions(list, bindings) do
    Enum.map_join(list, " and ", fn condition ->
      Enum.map_join(condition, " ", &to_string(Map.get(bindings, &1, &1)))
    end)
  end
end
