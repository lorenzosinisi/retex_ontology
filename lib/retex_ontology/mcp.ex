defmodule RetexOntology.MCP do
  @moduledoc """
  An MCP server on stdin and stdout, one JSON message per line.

  It serves both kinds of client: those that open with `initialize` (protocol
  2025-11-25 and earlier) and stateless ones that send their version in `_meta` with
  every request (2026-07-28).
  """

  alias RetexOntology.{Store, Tools}

  @modern ["2026-07-28"]
  @legacy ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @version_key "io.modelcontextprotocol/protocolVersion"
  @info %{"name" => "retex-ontology", "version" => Mix.Project.config()[:version]}
  @instructions "The shared model of this company or project. Call overview first, look facts up " <>
                  "here instead of guessing, call can before any action it defines, and assert " <>
                  "what you learn, with a source."

  @doc "Serves until stdin closes."
  def serve(%Store{} = store) do
    # Bytes in, bytes out: JSON is UTF-8 whatever the terminal's locale is.
    :io.setopts(:standard_io, binary: true, encoding: :latin1)
    loop(store)
  end

  defp loop(store) do
    case IO.binread(:stdio, :line) do
      line when is_binary(line) ->
        {reply, store} =
          if String.trim(line) == "", do: {nil, store}, else: handle_line(line, store)

        if reply, do: IO.binwrite(:stdio, [JSON.encode!(reply), "\n"])
        loop(store)

      _eof_or_error ->
        :ok
    end
  end

  @doc "Handles one line. Returns `{reply_map | nil, store}`."
  def handle_line(line, store) do
    case JSON.decode(line) do
      {:ok, %{"method" => method} = message} when is_binary(method) ->
        if Map.has_key?(message, "id"), do: request(message, store), else: {nil, store}

      {:ok, %{"id" => _}} ->
        # A response; this server never sends requests.
        {nil, store}

      {:ok, _} ->
        {error(nil, -32600, "Invalid request"), store}

      {:error, _} ->
        {error(nil, -32700, "Parse error"), store}
    end
  end

  defp request(%{"id" => id, "method" => method} = message, store) do
    params = if is_map(message["params"]), do: message["params"], else: %{}

    case get_in(params, ["_meta", @version_key]) do
      nil ->
        respond(id, method, params, store, :legacy)

      version when version in @modern ->
        respond(id, method, params, store, :modern)

      version ->
        data = %{"supported" => @modern ++ @legacy, "requested" => version}
        {error(id, -32022, "Unsupported protocol version", data), store}
    end
  end

  defp respond(id, "initialize", params, store, _era) do
    asked = params["protocolVersion"]

    result = %{
      "protocolVersion" => if(asked in @legacy, do: asked, else: hd(@legacy)),
      "capabilities" => %{"tools" => %{}},
      "serverInfo" => @info,
      "instructions" => @instructions
    }

    {ok(id, result, :legacy), store}
  end

  defp respond(id, "server/discover", _params, store, _era) do
    result = %{
      "supportedVersions" => @modern ++ @legacy,
      "capabilities" => %{"tools" => %{}},
      "serverInfo" => @info,
      "instructions" => @instructions
    }

    {ok(id, cacheable(result), :modern), store}
  end

  defp respond(id, "ping", _params, store, :legacy), do: {ok(id, %{}, :legacy), store}

  defp respond(id, "tools/list", _params, store, era) do
    tools =
      for tool <- Tools.list() do
        %{
          "name" => "ontology_" <> tool.name,
          "description" => tool.description,
          "inputSchema" => tool.input,
          "annotations" => %{
            "readOnlyHint" => tool.read_only,
            "destructiveHint" => tool.name in ["retract", "define", "assert"],
            "openWorldHint" => false
          }
        }
      end

    result = %{"tools" => tools}
    {ok(id, if(era == :modern, do: cacheable(result), else: result), era), store}
  end

  defp respond(id, "tools/call", %{"name" => "ontology_" <> name} = params, store, era) do
    if Enum.any?(Tools.list(), &(&1.name == name)) do
      {status, text, store} = safely(store, name, params["arguments"] || %{})
      content = [%{"type" => "text", "text" => text}]
      {ok(id, %{"content" => content, "isError" => status == :error}, era), store}
    else
      {error(id, -32602, "Unknown tool: ontology_#{name}"), store}
    end
  end

  defp respond(id, "tools/call", params, store, _era),
    do: {error(id, -32602, "Unknown tool: #{inspect(params["name"])}"), store}

  defp respond(id, method, _params, store, _era),
    do: {error(id, -32601, "Method not found: #{method}"), store}

  # One bad call must not take the server down with it.
  defp safely(store, name, args) do
    Tools.call(store, name, args)
  rescue
    e ->
      IO.puts(:stderr, Exception.format(:error, e, __STACKTRACE__))
      {:error, "internal error: #{Exception.message(e)}", store}
  end

  defp cacheable(result),
    do: Map.merge(result, %{"ttlMs" => 3_600_000, "cacheScope" => "private"})

  defp ok(id, result, :legacy), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp ok(id, result, :modern) do
    result =
      Map.merge(result, %{
        "resultType" => "complete",
        "_meta" => %{"io.modelcontextprotocol/serverInfo" => @info}
      })

    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  defp error(id, code, message, data \\ nil) do
    error = %{"code" => code, "message" => message}
    error = if data, do: Map.put(error, "data", data), else: error
    %{"jsonrpc" => "2.0", "id" => id, "error" => error}
  end
end
