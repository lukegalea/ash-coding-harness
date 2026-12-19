# What fills a run's largest prompt: the messages sent at each run's peak model call, split into
# replayed reasoning (`thinking` parts of earlier assistant turns) and everything else, with the
# provider's own input-token count for that call. The window question needs this because evicting
# exploration results (context_replay.exs) cannot lower a peak that reasoning fills.
#
#   REPLAY_MODEL="qwen/qwen3.8-27b" PGPORT=5444 mix run priv/bench/replayed_reasoning.exs [top-n]
#
# Output: REASONING run=<id> peak_input=<tokens> messages=<n> thinking_parts=<n> thinking_tokens~=<n>
# (bytes / 4) share=<% of the peak input>, one line per run, largest peaks first.

import Ecto.Query

top =
  case System.argv() do
    [n | _] -> String.to_integer(n)
    _ -> 8
  end

pattern = "#{System.get_env("REPLAY_MODEL", "")}%"

peaks =
  Harness.Repo.all(
    from(m in "model_calls",
      where: like(m.caller, "run:%") and not is_nil(m.usage) and like(m.model, ^pattern),
      select: %{id: type(m.id, :string), caller: m.caller, usage: m.usage}
    )
  )
  |> Enum.flat_map(fn r ->
    case :erlang.binary_to_term(r.usage) do
      %{input_tokens: n} when is_integer(n) and n > 0 ->
        [{hd(Regex.run(~r/^run:([0-9a-f-]{36})/, r.caller, capture: :all_but_first)), n, r.id}]

      _ ->
        []
    end
  end)
  |> Enum.group_by(&elem(&1, 0))
  |> Enum.map(fn {run, calls} -> {run, Enum.max_by(calls, &elem(&1, 1))} end)
  |> Enum.sort_by(fn {_run, {_, n, _}} -> -n end)
  |> Enum.take(top)

for {run, {_, peak_input, call_id}} <- peaks do
  [%{input: input}] =
    Harness.Repo.all(
      from(m in "model_calls", where: type(m.id, :string) == ^call_id, select: %{input: m.input})
    )

  messages = :erlang.binary_to_term(input)
  parts = Enum.flat_map(messages, fn m -> m |> Map.get(:content) |> List.wrap() end)

  bytes = fn type ->
    parts
    |> Enum.filter(&(Map.get(&1, :type) == type))
    |> Enum.map(&byte_size(to_string(Map.get(&1, :text) || "")))
    |> Enum.sum()
  end

  thinking = bytes.(:thinking)
  tokens = div(thinking, 4)

  IO.puts(
    "REASONING run=#{String.slice(run, 0, 8)} peak_input=#{peak_input} messages=#{length(messages)} " <>
      "thinking_parts=#{Enum.count(parts, &(Map.get(&1, :type) == :thinking))} " <>
      "thinking_tokens~=#{tokens} text_tokens~=#{div(bytes.(:text), 4)} " <>
      "share=#{round(100 * tokens / peak_input)}%"
  )
end
