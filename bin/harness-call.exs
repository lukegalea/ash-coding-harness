# The client half of bin/harness: one call into the running node, the answer on stdout, the exit code
# as the verb's. `submit` reads the task file here and sends its text.
[node | argv] = System.argv()
node = String.to_atom(node)

opts =
  case argv do
    ["submit", file | _] ->
      case File.read(file) do
        {:ok, text} -> %{task_text: text}
        {:error, reason} ->
          IO.puts(~s({"error":"cannot read #{file}: #{:file.format_error(reason)}"}))
          System.halt(1)
      end

    _ ->
      %{}
  end

case Node.connect(node) do
  true ->
    {code, json} = :erpc.call(node, Harness.Drive.CLI, :run, [argv, opts], 60_000)
    IO.puts(json)
    System.halt(code)

  _ ->
    IO.puts(~s({"error":"no runtime at #{node}; start it with: bin/harness serve"}))
    System.halt(1)
end
