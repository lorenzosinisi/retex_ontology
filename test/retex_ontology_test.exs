defmodule RetexOntologyTest do
  use ExUnit.Case, async: true

  alias RetexOntology, as: O
  alias RetexOntology.{Action, Store}

  @acme Path.expand("../examples/acme/ontology", __DIR__)

  defp build(schema, facts) do
    {:ok, onto} = O.new(schema)
    {:ok, onto} = O.assert(onto, facts)
    onto
  end

  defp acme do
    {:ok, %{onto: onto}} = Store.open(@acme)
    onto
  end

  defp messages(onto), do: Enum.map(O.validate(onto), & &1.message)

  describe "inference" do
    @org %{
      "classes" => %{"Person" => %{}, "Team" => %{}},
      "properties" => %{
        "team" => %{"domain" => "Person", "range" => "Team"},
        "owner" => %{"domain" => "Team", "range" => "Person"},
        "boss" => %{"range" => "Person"}
      },
      "rules" => [
        %{
          "id" => "boss",
          "if" => [["?p", "team", "?t"], ["?t", "owner", "?o"]],
          "then" => [["?p", "boss", "?o"]]
        }
      ]
    }

    test "a join across entities yields every match, whatever the order of the facts" do
      facts = [
        {"ann", "team", "pay"},
        {"bob", "team", "tax"},
        {"cy", "team", "pay"},
        {"pay", "owner", "zed"},
        {"tax", "owner", "yan"}
      ]

      for _ <- 1..20 do
        onto = build(@org, Enum.shuffle(facts))

        assert {:ok, results} = O.query(onto, [["?p", "boss", "?o"]])

        assert Enum.sort(Enum.map(results, &{&1["?p"], &1["?o"]})) ==
                 [{"ann", "zed"}, {"bob", "yan"}, {"cy", "zed"}]
      end
    end

    test "class hierarchy, inverse, symmetric, sub-property and transitive" do
      onto =
        build(
          %{
            "classes" => %{
              "Thing" => %{},
              "Component" => %{"is_a" => "Thing"},
              "Service" => %{"is_a" => "Component"}
            },
            "properties" => %{
              "calls" => %{"range" => "Service", "sub_property_of" => "depends_on"},
              "depends_on" => %{
                "range" => "Service",
                "transitive" => true,
                "inverse_of" => "needed_by"
              },
              "needed_by" => %{"range" => "Service"},
              "peers" => %{"range" => "Service", "symmetric" => true}
            }
          },
          [
            {"a", "is_a", "Service"},
            {"a", "calls", "b"},
            {"b", "calls", "c"},
            {"a", "peers", "c"}
          ]
        )

      assert O.fact?(onto, {"a", "is_a", "Thing"})
      assert O.fact?(onto, {"a", "depends_on", "c"})
      refute O.fact?(onto, {"a", "calls", "c"})
      assert O.fact?(onto, {"c", "needed_by", "a"})
      assert O.fact?(onto, {"c", "peers", "a"})
    end

    test "cycles end, and agree with a plain transitive closure on random graphs" do
      schema = %{
        "classes" => %{"N" => %{}},
        "properties" => %{"to" => %{"range" => "N", "transitive" => true}}
      }

      for seed <- 1..25 do
        :rand.seed(:exsss, {seed, 1, 1})
        edges = for _ <- 1..18, do: {:rand.uniform(9), :rand.uniform(9)}
        onto = build(schema, for({a, b} <- edges, do: {"n#{a}", "to", "n#{b}"}))

        expected =
          edges
          |> MapSet.new()
          |> closure()
          |> MapSet.new(fn {a, b} -> {"n#{a}", "to", "n#{b}"} end)

        assert MapSet.new(O.facts(onto)) == expected
      end
    end

    defp closure(set) do
      next = for {a, b} <- set, {^b, c} <- set, into: set, do: {a, c}
      if next == set, do: set, else: closure(next)
    end

    test "retracting removes exactly what rested on the fact" do
      onto =
        build(@org, [{"ann", "team", "pay"}, {"pay", "owner", "zed"}, {"pay", "owner", "yan"}])

      {:ok, onto} = O.retract(onto, [{"pay", "owner", "zed"}])
      refute O.fact?(onto, {"ann", "boss", "zed"})
      assert O.fact?(onto, {"ann", "boss", "yan"})
      assert {:error, [message]} = O.retract(onto, [{"ann", "boss", "yan"}])
      assert message =~ "inferred"
    end

    test "a proof ends in recorded facts with their source" do
      {:ok, onto} = O.new(@org)

      {:ok, onto} =
        O.assert(onto, [{"ann", "team", "pay"}, {"pay", "owner", "zed"}], %{"source" => "wiki"})

      assert {:derived, _, "rule boss",
              [{:asserted, {"ann", "team", "pay"}, %{"source" => "wiki"}}, {:asserted, _, _}]} =
               O.explain(onto, {"ann", "boss", "zed"})
    end
  end

  describe "query" do
    test "comparisons, negation and variable properties" do
      onto = acme()
      assert {:ok, [%{"?p" => "bianchi"}]} = O.query(onto, [["?p", "hours_left", ">", 6]])

      assert {:ok, idle} = O.query(onto, [["?a", "is_a", "Aircraft"], ["not", "_", "uses", "?a"]])
      assert Enum.map(idle, & &1["?a"]) == ["I-ACMB", "I-ACMC", "I-ACMD"]

      assert {:ok, [%{"?how" => "uses"}]} = O.query(onto, [["AA284", "?how", "I-ACMA"]])
      assert {:error, _} = O.query(onto, [["?p", "hours_left", 6], ["?q", "<", 2]])
      assert {:error, _} = O.query(onto, "hours_left")
    end
  end

  describe "validation" do
    test "reports facts that don't fit the model" do
      onto = acme()

      for {fact, expected} <- [
            {{"AA284", "colour", "red"}, "unknown property colour"},
            {{"rossi", "uses", "I-ACMB"}, "uses is for Flight"},
            {{"AA284", "flown_by", "ana"}, "flown_by points at Pilot"},
            {{"AA284", "flown_by", "nobody"}, "nobody has no is_a yet"},
            {{"I-ACMA", "maintenance", "fine"}, "must be one of"},
            {{"AA284", "uses", "I-ACMB"}, "2 values for uses"},
            {{"AA284", "delay_minutes", "long"}, "expected integer"},
            {{"x", "is_a", "Boat"}, "unknown class Boat"}
          ] do
        {:ok, bad} = O.assert(onto, [fact])

        assert Enum.any?(messages(bad), &(&1 =~ expected)),
               "#{inspect(fact)}: #{inspect(messages(bad))}"
      end

      assert messages(onto) == []
    end

    test "a violation with \"not\" clears once the missing fact arrives" do
      onto =
        build(
          %{
            "classes" => %{"S" => %{}},
            "properties" => %{"owner" => %{"range" => "string"}},
            "rules" => [
              %{
                "id" => "owned",
                "if" => [["?s", "is_a", "S"], ["not", "?s", "owner", "_"]],
                "violation" => "?s has no owner"
              }
            ]
          },
          [{"a", "is_a", "S"}]
        )

      assert messages(onto) == ["a has no owner [rule owned]"]
      {:ok, onto} = O.assert(onto, [{"a", "owner", "ann"}])
      assert messages(onto) == []
    end

    test "mistakes in the model are caught before anything runs" do
      rule = fn r -> %{"rules" => [Map.put(r, "id", "r")]} end
      p = %{"p" => %{"range" => "string"}}

      for {schema, expected} <- [
            {%{"classes" => %{"A" => %{"is_a" => "B"}}}, "unknown class B"},
            {%{"classes" => %{"A" => %{"isa" => "B"}}}, "unknown key \"isa\""},
            {%{"properties" => %{"p" => %{}}}, "needs a \"range\""},
            {%{"properties" => %{"p" => %{"range" => "string", "transitive" => true}}},
             "only makes sense"},
            {rule.(%{"if" => [["?a", "q", "?b"]], "then" => [["?a", "q", 1]]}),
             "unknown property q"},
            {Map.put(
               rule.(%{"if" => [["?a", "p", "?b"]], "then" => [["?c", "p", 1]]}),
               "properties",
               p
             ), "?c is used"},
            {rule.(%{
               "if" => [["?a", "p", "?b"], ["not", "?a", "p", 1]],
               "then" => [["?a", "p", 1]]
             }), "\"not\" only works"},
            {rule.(%{"if" => "nope", "then" => []}), "conditions must be"},
            {%{"actions" => %{"go" => %{"effects" => [["?who", "is_a", "x"]]}}},
             "effect uses unknown ?who"},
            {%{"classes" => []}, "must be an object"}
          ] do
        assert {:error, errors} = O.new(schema)
        assert Enum.any?(errors, &(&1 =~ expected)), inspect(errors)
      end
    end
  end

  describe "what_if and actions" do
    test "a delay spreads down the chain, and nothing is kept" do
      onto = acme()
      {:ok, diff} = O.what_if(onto, [{"AA284", "delay_minutes", 180}])
      assert {"AA285", "at_risk", true} in diff.added
      assert {"AA286", "at_risk", true} in diff.added
      refute O.fact?(onto, {"AA285", "at_risk", true})

      {:ok, short} = O.what_if(onto, [{"AA284", "delay_minutes", 30}])
      assert short.added == [{"AA284", "delay_minutes", 30}]
    end

    test "verdicts" do
      onto = acme()

      check = fn actor, aircraft ->
        {:ok, r} =
          Action.check(onto, "swap_aircraft", "AA284",
            actor: actor,
            params: %{"aircraft" => aircraft}
          )

        r
      end

      ok = check.("ana", "I-ACMB")
      assert ok.verdict == :allowed
      assert ok.how == "opsctl assign --flight AA284 --tail I-ACMB"
      assert {"AA284", "uses", "I-ACMA"} in ok.diff.removed

      assert %{verdict: :needs_approval, approvals: ["maintenance control"]} =
               check.("ana", "I-ACMC")

      assert %{verdict: :denied, reasons: [grounded]} = check.("ana", "I-ACMD")
      assert grounded =~ "which is grounded"
      assert %{verdict: :denied, reasons: [who]} = check.("luca", "I-ACMB")
      assert who =~ "luca is not allowed"
      assert %{verdict: :denied, reasons: [_]} = check.(nil, "I-ACMB")

      assert %{verdict: :denied, reasons: ["param aircraft: \"rossi\" is not a Aircraft"]} =
               check.("ana", "rossi")

      assert {:error, _} = Action.check(onto, "fly", "AA284")
    end
  end

  test "to_wmes/1 feeds a plain Retex network" do
    wmes = O.to_wmes(acme())

    assert Enum.any?(
             wmes,
             &match?(%Retex.Wme{identifier: "rossi", attribute: "is_a", value: "Person"}, &1)
           )
  end

  test "resolve/2 finds other names and suggests close ones" do
    assert O.resolve(acme(), "fleet:0091") == {:ok, "I-ACMA"}
    assert O.resolve(acme(), "aa284") == {:ok, "AA284"}
    assert {:error, close} = O.resolve(acme(), "biancchi")
    assert "bianchi" in close
  end
end
