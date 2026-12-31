defmodule RetexOntology.JSONFormat do
  @moduledoc "Readable JSON with a stable key order, so that diffs stay small."

  @width 88
  @order ~w(name id description is_a on domain range params who if requires forbidden approval
            then violation effects how because from classes properties rules actions)

  def pretty(term), do: IO.iodata_to_binary([render(term, 0), "\n"])

  def inline_object(pairs) do
    "{" <> Enum.map_join(pairs, ", ", fn {k, v} -> [JSON.encode!(k), ": ", inline(v)] end) <> "}"
  end

  defp render(term, depth) do
    flat = inline(term)

    if String.length(flat) + depth * 2 <= @width and not (depth == 0 and is_map(term)) do
      flat
    else
      pad = String.duplicate("  ", depth + 1)
      close = String.duplicate("  ", depth)

      case term do
        %{} when map_size(term) > 0 ->
          items =
            for {k, v} <- ordered(term), do: [pad, JSON.encode!(k), ": ", render(v, depth + 1)]

          ["{\n", Enum.intersperse(items, ",\n"), "\n", close, "}"]

        [_ | _] ->
          items = for v <- term, do: [pad, render(v, depth + 1)]
          ["[\n", Enum.intersperse(items, ",\n"), "\n", close, "]"]

        _ ->
          flat
      end
    end
  end

  defp inline(%{} = map), do: inline_object(ordered(map))
  defp inline(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &inline/1) <> "]"
  defp inline(value), do: JSON.encode!(value)

  defp ordered(map) do
    Enum.sort_by(map, fn {k, _} -> {Enum.find_index(@order, &(&1 == k)) || 999, k} end)
  end
end
