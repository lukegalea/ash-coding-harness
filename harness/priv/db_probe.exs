alias Harness.{ModelCall, Execution}

owner = Harness.Dev.Seeds.owner()

IO.puts("== runs ==")

{:ok, runs} =
  Ash.read(
    Ash.Query.new(Execution.Run).limit(5).order(:inserted_at, :desc),
    actor: owner
  )

Enum.each(runs, fn run ->
  IO.puts(
    "run #{run.id} status=#{run.status} failure_class=#{inspect(run.failure_class)} " <>
      "error_code=#{inspect(run.error_code)} step_count=#{run.step_count} " <>
      "tool_calls=#{run.tool_call_count} budget_spent=#{inspect(run.budget_spent)} " <>
      "epoch=#{inspect(run.lease_epoch)}"
  )
end)

IO.puts("== model_calls ==")

{:ok, calls} =
  Ash.read(
    Ash.Query.new(ModelCall).limit(10),
    actor: owner
  )

Enum.each(calls, fn m ->
  output_text =
    case m.output do
      %{output_text: t} -> t |> to_string() |> String.slice(0, 80)
      other -> inspect(other) |> String.slice(0, 80)
    end

  IO.puts(
    "model_call #{m.id} caller=#{m.caller} status=#{m.status} " <>
      "usage=#{inspect(m.usage) |> String.slice(0, 60)} " <>
      "error=#{inspect(m.error) |> String.slice(0, 100)} " <>
      "text=#{inspect(output_text)}"
  )
end)

IO.puts("== steps ==")

{:ok, steps} =
  Ash.read(
    Ash.Query.new(Execution.Step).limit(10),
    actor: owner
  )

Enum.each(steps, fn s ->
  IO.puts(
    "step run=#{s.run_id} seq=#{s.seq} role=#{s.role} status=#{s.status}"
  )
end)
