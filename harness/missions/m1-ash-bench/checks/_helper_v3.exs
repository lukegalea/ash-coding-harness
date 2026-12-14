# Helpers for the v3 check scripts (rename tickets). Loads the v2 helper too.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

defmodule Check3 do
  @moduledoc "Alias-aware search for the call sites of one function, over the project's own sources."

  @doc "Source files under `roots` (relative to the harness app), the bench's hidden/protected material excluded."
  def files(roots \\ ["lib", "test", "config", "priv"]) do
    roots
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.{ex,exs}")))
    |> Enum.reject(&String.contains?(&1, ["/deps/", "/_build/", "priv/bench/", "priv/repo/"]))
    |> Enum.sort()
  end

  @doc """
  `\"file:line\"` of every remote call `Mod.fun(...)` (also `&Mod.fun/n` and `|> Mod.fun()`), where `Mod`
  is resolved through the file's own `alias` lines. Local calls inside the defining module are not seen
  (an undefined local call does not compile).
  """
  def calls_to(mod, fun, files \\ files()) do
    target = mod |> Module.split() |> Enum.map(&String.to_atom/1)

    for file <- files, {:ok, ast} <- [Code.string_to_quoted(File.read!(file))], line <- scan(ast, target, fun) do
      "#{file}:#{line}"
    end
  end

  @doc "`\"file:line\"` of every line of the sources that matches `regex`."
  def grep(regex, files \\ files()) do
    for file <- files,
        {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
        Regex.match?(regex, line),
        do: "#{file}:#{n}"
  end

  defp scan(ast, target, fun) do
    aliases = aliases(ast)

    {_, hits} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, [first | rest] = parts}, ^fun]}, meta, _args} = node, acc ->
          resolved = case aliases do
            %{^first => base} -> base ++ rest
            _ -> parts
          end

          if resolved == target, do: {node, [meta[:line] | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(hits)
  end

  defp aliases(ast) do
    {_, acc} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]} = n, acc ->
          {n, Map.put(acc, List.last(parts), parts)}

        {:alias, _, [{:__aliases__, _, parts}, opts]} = n, acc when is_list(opts) ->
          case Keyword.get(opts, :as) do
            {:__aliases__, _, [as]} -> {n, Map.put(acc, as, parts)}
            _ -> {n, acc}
          end

        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, subs}]} = n, acc ->
          acc = Enum.reduce(subs, acc, fn {:__aliases__, _, p}, a -> Map.put(a, List.last(p), base ++ p) end)
          {n, acc}

        n, acc ->
          {n, acc}
      end)

    acc
  end
end
