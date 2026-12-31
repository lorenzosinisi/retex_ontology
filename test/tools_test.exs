defmodule RetexOntology.ToolsTest do
  use ExUnit.Case, async: true

  alias RetexOntology.{MCP, Store, Tools}

  setup do
    dir = Path.join(System.tmp_dir!(), "onto-#{System.unique_integer([:positive])}")
    File.cp_r!(Path.expand("../examples/acme/ontology", __DIR__), dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, store} = Store.open(dir)
    %{store: store, dir: dir}
  end

  test "assert saves with its source and survives a reload", %{store: store, dir: dir} do
    args = %{
      "facts" => [["AA284", "delay_minutes", 180]],
      "source" => "Torre di controllo, «città»"
    }

    assert {:ok, text, _} = Tools.call(store, "assert", args)
    assert text =~ "AA286 at_risk true"

    {:ok, again} = Store.open(dir)
    assert {:ok, proof, _} = Tools.call(again, "explain", %{"fact" => ["AA286", "at_risk", true]})
    assert proof =~ "«città»"
    refute File.read!(Path.join(dir, "facts.jsonl")) =~ "at_risk"
  end

  test "a refused assert leaves the files alone", %{store: store, dir: dir} do
    before = File.read!(Path.join(dir, "facts.jsonl"))
    wrong = %{"facts" => [["AA284", "uses", "I-ACMD"]], "source" => "t", "replace" => true}
    assert {:error, text, store} = Tools.call(store, "assert", wrong)
    assert text =~ "accept_violations"

    assert {:error, _, store} =
             Tools.call(store, "assert", %{
               "facts" => [["a", "b", "c"]],
               "source" => "t",
               "accept_violations" => true
             })

    assert {:error, "missing argument source", store} =
             Tools.call(store, "assert", %{"facts" => [["a", "b", "c"]]})

    assert File.read!(Path.join(dir, "facts.jsonl")) == before

    assert {:ok, _, store} =
             Tools.call(store, "assert", Map.put(wrong, "accept_violations", true))

    assert {:ok, text, _} = Tools.call(store, "validate", %{})

    assert text ==
             "error: AA284 is assigned I-ACMD, which is grounded [rule no-grounded-aircraft]"

    text = File.read!(Path.join(dir, "facts.jsonl"))

    assert length(String.split(text, "\n", trim: true)) ==
             length(String.split(before, "\n", trim: true))
  end

  test "define edits the model, keeps facts, and refuses a broken one", %{store: store, dir: dir} do
    assert {:error, text, store} =
             Tools.call(store, "define", %{"remove" => %{"classes" => ["Pilot"]}})

    assert text =~ "unknown class Pilot"

    assert {:ok, _, store} =
             Tools.call(store, "define", %{
               "properties" => %{
                 "seats" => %{"domain" => "Aircraft", "range" => "integer", "required" => true}
               }
             })

    assert {:ok, text, _} = Tools.call(store, "validate", %{})
    assert text =~ "I-ACMB (Aircraft) has no seats"
    assert {:ok, _} = Store.open(dir)
  end

  test "changes made by another process are picked up", %{store: store, dir: dir} do
    {:ok, other} = Store.open(dir)

    {:ok, _, _} =
      Tools.call(other, "assert", %{"facts" => [["LIS", "is_a", "Airport"]], "source" => "t"})

    assert {:ok, text, store} = Tools.call(store, "describe", %{"entity" => "LIS"})
    assert text =~ "is_a Airport"
    assert {:ok, _, _} = Tools.call(store, "retract", %{"facts" => [["LIS", "is_a", "Airport"]]})
    assert {:ok, store} = Store.refresh(other)
    assert {:error, _, _} = Tools.call(store, "describe", %{"entity" => "LIS"})
  end

  test "bad arguments are errors, never crashes", %{store: store} do
    for {tool, args} <- [
          {"query", %{"where" => []}},
          {"query", %{"where" => [["?a"]]}},
          {"query", %{"where" => [["?a", "nope", "?b"]]}},
          {"query", %{"where" => "x"}},
          {"explain", %{"fact" => ["a"]}},
          {"explain", %{"fact" => ["a", "b", "c"]}},
          {"what_if", %{}},
          {"what_if", %{"add" => ["x"]}},
          {"what_if", %{"add" => [["?x", "is_a", "Flight"]]}},
          {"can", %{"action" => "x", "target" => "y"}},
          {"define", %{}},
          {"define", %{"classes" => %{"A" => 1}}},
          {"define", %{"rules" => [1]}},
          {"retract", %{"facts" => [["a", "b", "c"]]}},
          {"nope", %{}},
          {"overview", []}
        ] do
      assert {:error, text, _} = Tools.call(store, tool, args)
      assert is_binary(text) and text != ""
    end
  end

  defp rpc(store, message) do
    {reply, _} = MCP.handle_line(JSON.encode!(Map.put(message, "jsonrpc", "2.0")), store)
    reply
  end

  test "MCP for clients that initialize", %{store: store} do
    init =
      rpc(store, %{
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      })

    assert init["result"]["protocolVersion"] == "2025-06-18"
    assert rpc(store, %{"method" => "notifications/initialized"}) == nil

    tools = rpc(store, %{"id" => 2, "method" => "tools/list"})["result"]
    assert length(tools["tools"]) == 10
    refute Map.has_key?(tools, "resultType")

    call = %{
      "id" => 3,
      "method" => "tools/call",
      "params" => %{"name" => "ontology_describe", "arguments" => %{"entity" => "nope"}}
    }

    assert rpc(store, call)["result"]["isError"]
  end

  test "MCP for stateless clients", %{store: store} do
    meta = fn v ->
      %{
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => v,
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    end

    now = meta.("2026-07-28")

    found = rpc(store, %{"id" => "d", "method" => "server/discover", "params" => now})["result"]
    assert "2026-07-28" in found["supportedVersions"]
    assert %{"resultType" => "complete", "ttlMs" => _, "cacheScope" => "private"} = found

    params = Map.merge(now, %{"name" => "ontology_overview"})
    result = rpc(store, %{"id" => 1, "method" => "tools/call", "params" => params})["result"]

    assert %{
             "resultType" => "complete",
             "isError" => false,
             "content" => [%{"text" => "# Acme" <> _}]
           } = result

    error =
      rpc(store, %{"id" => 2, "method" => "tools/list", "params" => meta.("1900-01-01")})["error"]

    assert %{"code" => -32022, "data" => %{"requested" => "1900-01-01"}} = error
  end

  test "MCP protocol errors", %{store: store} do
    assert {%{"error" => %{"code" => -32700}}, _} = MCP.handle_line("{", store)
    assert {%{"error" => %{"code" => -32600}}, _} = MCP.handle_line("[]", store)
    assert rpc(store, %{"id" => 1, "method" => "x"})["error"]["code"] == -32601

    assert rpc(store, %{"id" => 1, "method" => "tools/call", "params" => %{"name" => "x"}})[
             "error"
           ]["code"] == -32602
  end
end
