defmodule Harness.Execution.ChildEnvGuardTest do
  @moduledoc """
  Guards the one environment and the `sh` shim at the source level:

    * every `System.cmd/3` in `lib/` that starts something in a workspace runs
      with `ChildEnv.for_child/1` in its `:env` option;
    * the command it launches goes through an inner `sh -c` (the shim on
      `PATH` is a `sh`), so the shim sees it and gives it the process view;
    * only reviewed harness-side calls may skip both: the harness's own git
      plumbing, which never executes repository code, and the fixed tools
      listed below.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../../lib", __DIR__)

  # Reviewed allow-list: calls that do not execute repository or agent code.
  # Git plumbing reads and writes a workspace but never runs code from it.
  @harness_calls [
    # git plumbing
    {"harness/drive/acceptance_signature.ex", "git", "origin URL read"},
    {"harness/drive/checkout.ex", "git", "checkout plumbing"},
    {"harness/execution/workspace_git.ex", "git", "recorded git dirs"},
    {"harness/drive/diff.ex", "git", "diff and index plumbing"},
    {"harness/mission/ex_unit_check.ex", "git", "base test tree archive"},
    {"harness/mission/sandbox.ex", "git", "sandbox bundle and refs"},
    {"harness/mission/sandbox/fake.ex", "git", "fake sandbox clone"},
    {"harness/mission/workspace_ops.ex", "git", "workspace git commands"},
    {"harness/vendor/pin.ex", "git", "vendor pin checkout"},
    # harness-side process/file/network tools (no repository code executed)
    {"harness/daemons/pool.ex", "kill", "daemon stop and orphan reaping"},
    {"harness/drive/acceptance_signature.ex", "ssh-keygen", "signature key inspection"},
    {"harness/drive/acceptance_signature.ex", "sh", "ssh-keygen verification"},
    {"harness/drive/data.ex", "chmod", "staged data permissions"},
    {"harness/drive/data.ex", "cp", "staged data copy"},
    {"harness/execution/child_env.ex", "timeout", "process-view probe"},
    {"harness/execution/closed_child_view.ex", "timeout", "closed-view probe"},
    {"harness/mission/ex_unit_check.ex", "tar", "base test tree extraction"},
    {"harness/mission/sandbox/ssh.ex", "/bin/sh", "ssh transport client"},
    {"harness/mission/workspace_ops.ex", "psql", "workspace database provisioning"},
    {"harness/vendor/pin.ex", "mix", "vendor package setup"},
    {"harness/vendor/pin.ex", "/usr/bin/gh", "vendor repository metadata"}
  ]

  test "every System.cmd in lib that can run worktree code uses ChildEnv and an inner sh" do
    calls =
      @lib
      |> Path.join("**/*.ex")
      |> Path.wildcard()
      |> Enum.flat_map(&calls_in_file/1)

    assert length(calls) >= 20, "the guard found too few System.cmd calls: #{length(calls)}"
    assert Enum.any?(calls, &(&1.file == "harness/daemons/pool.ex"))
    assert Enum.any?(calls, &(&1.file == "harness/drive/port.ex"))

    bad =
      Enum.reject(calls, fn call ->
        allowed?(call) or (child_env?(call) and inner_sh?(call))
      end)

    assert bad == [],
           "System.cmd calls that can start worktree/agent code must pass ChildEnv.for_child " <>
             "and launch through an inner `sh -c`:\n" <>
             Enum.map_join(bad, "\n", fn call ->
               "  #{call.file}:#{call.line} #{call.function}: " <>
                 "command=#{inspect(Macro.to_string(call.script || call.command))}; " <>
                 "env=#{inspect(call.env && Macro.to_string(call.env))}"
             end)
  end

  test "the classifier rejects a worktree launch without ChildEnv or without an inner sh" do
    missing_env = """
    defmodule Sample do
      defp launch do
        full = "cd work && timeout 10 sh -c 'mix test'"
        System.cmd("/bin/sh", ["-c", full])
      end
    end
    """

    assert [offence] = offences(missing_env)
    assert offence =~ "sample.launch"
    assert offence =~ "ChildEnv"

    missing_inner_sh = """
    defmodule Sample do
      defp launch do
        System.cmd("/bin/sh", ["-c", "mix test"],
          env: Harness.Execution.ChildEnv.for_child(closed_view: false)
        )
      end
    end
    """

    assert [offence] = offences(missing_inner_sh)
    assert offence =~ "sample.launch"
    assert offence =~ "inner sh -c"

    good = """
    defmodule Sample do
      defp launch do
        full = "cd work && timeout 10 sh -c 'mix test'"
        System.cmd("/bin/sh", ["-c", full],
          env: Harness.Execution.ChildEnv.for_child(closed_view: false)
        )
      end
    end
    """

    assert [] = offences(good)
  end

  test "every ChildEnv.for_child call states closed_view" do
    bad =
      @lib
      |> Path.join("**/*.ex")
      |> Path.wildcard()
      |> Enum.flat_map(fn file ->
        ast = file |> File.read!() |> Code.string_to_quoted!(file: file)

        {_, hits} =
          Macro.prewalk(ast, [], fn
            {{:., _, [{:__aliases__, _, [:Harness, :Execution, :ChildEnv]}, :for_child]}, meta,
             _args} = node,
            acc ->
              {node, [{Path.relative_to(file, @lib), meta[:line], Macro.to_string(node)} | acc]}

            {{:., _, [{:__aliases__, _, [:ChildEnv]}, :for_child]}, meta, _args} = node, acc ->
              {node, [{Path.relative_to(file, @lib), meta[:line], Macro.to_string(node)} | acc]}

            node, acc ->
              {node, acc}
          end)

        hits
      end)

    assert bad != []

    missing =
      Enum.reject(bad, fn {_file, _line, text} -> text =~ "closed_view:" end)

    assert missing == [],
           "ChildEnv.for_child calls must state the view explicitly:\n" <>
             Enum.map_join(missing, "\n", fn {file, line, text} ->
               "  #{file}:#{line} #{text}"
             end)
  end

  defp offences(source) do
    source
    |> Code.string_to_quoted!(file: "sample.ex")
    |> calls_in_ast("sample.ex")
    |> Enum.reject(&(allowed?(&1) or (child_env?(&1) and inner_sh?(&1))))
    |> Enum.map(fn call ->
      missing =
        [
          not child_env?(call) && "ChildEnv",
          not inner_sh?(call) && "an inner sh -c"
        ]
        |> Enum.filter(& &1)

      "#{call.function}: #{inspect(Macro.to_string(call.script || call.command))} " <>
        "(missing #{Enum.join(missing, ", ")})"
    end)
  end

  defp calls_in_file(file) do
    file
    |> File.read!()
    |> Code.string_to_quoted!(file: file)
    |> calls_in_ast(Path.relative_to(file, @lib))
  end

  defp calls_in_ast(ast, file) do
    {_, definitions} =
      Macro.prewalk(ast, [], fn
        {kind, _meta, [head, opts]} = node, acc when kind in [:def, :defp] and is_list(opts) ->
          case Keyword.fetch(opts, :do) do
            {:ok, body} -> {node, [{function_name(head), body} | acc]}
            :error -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    definitions
    |> Enum.reverse()
    |> Enum.flat_map(fn {name, body} ->
      assignments = assignments(body)

      {_, calls} =
        Macro.prewalk(body, [], fn
          {{:., _, [{:__aliases__, _, [:System]}, :cmd]}, meta, args} = node, acc ->
            {node, [build_call(file, name, meta, args, assignments) | acc]}

          node, acc ->
            {node, acc}
        end)

      calls
    end)
    |> Enum.reverse()
  end

  defp build_call(file, function, meta, args, assignments) do
    {command, argv, opts} =
      case args do
        [command, argv, opts] -> {command, argv, opts}
        [command, argv] -> {command, argv, []}
        [command] -> {command, nil, []}
        _ -> {nil, nil, []}
      end

    script = shell_script(argv, assignments)

    %{
      file: file,
      function: "#{Path.basename(file, ".ex")}.#{function}",
      line: meta[:line],
      command: command,
      script: script,
      literal: command_literal(command, assignments),
      env: env_option(opts, assignments),
      inner_sh:
        script != nil and
          text_of(script, assignments) =~ ~r/(^|\s)sh\s+-c(\s|$)/
    }
  end

  defp shell_script(["-c", script], assignments), do: resolve(script, assignments)
  defp shell_script(_argv, _assignments), do: nil

  defp allowed?(%{file: file, literal: literal}) do
    Enum.any?(@harness_calls, fn {f, command, _reason} ->
      f == file and command == literal
    end)
  end

  defp child_env?(%{env: nil}), do: false

  defp child_env?(%{env: env}) do
    text = Macro.to_string(env)
    text =~ ~r/(ChildEnv\.for_child|Checks\.child_env)/
  end

  defp inner_sh?(%{inner_sh: inner_sh}), do: inner_sh

  defp command_literal(command, assignments) do
    case resolve(command, assignments) do
      literal when is_binary(literal) -> literal
      _ -> :dynamic
    end
  end

  defp env_option(opts, assignments) do
    if is_list(opts) do
      case Enum.find(opts, fn
             {:env, _value} -> true
             _ -> false
           end) do
        {:env, value} -> resolve(value, assignments)
        nil -> nil
      end
    end
  end

  defp text_of(expr, assignments) do
    expr |> resolve(assignments) |> Macro.to_string()
  end

  defp assignments(body) do
    {_, map} =
      Macro.prewalk(body, %{}, fn
        {:=, _, [{name, _, context}, rhs]} = node, acc
        when is_atom(name) and is_atom(context) ->
          {node, Map.put(acc, name, rhs)}

        node, acc ->
          {node, acc}
      end)

    map
  end

  defp resolve({name, _, context} = node, assignments)
       when is_atom(name) and is_atom(context) do
    case Map.get(assignments, name) do
      nil -> node
      rhs -> resolve(rhs, assignments)
    end
  end

  defp resolve(node, _assignments), do: node

  defp function_name({:when, _, [head, _guard]}), do: function_name(head)
  defp function_name({name, _, _}) when is_atom(name), do: name
  defp function_name(other), do: other
end
