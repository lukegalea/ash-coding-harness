# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.ExUnitCheck do
  @moduledoc """
  The harness side of the `exunit` observation (`AshAcceptance.AgentRun.Observe`):
  run one committed ExUnit test, or the tests tagged with one `ac` value, and
  record it as a `test` check carrying the checks envelope
  (`AshAcceptance.Checks.load/1`) on `results`.

  The check spec (`Harness.Mission.Catalogue.checks_from_criteria/1`,
  `Harness.Drive.Task`):

      %{"id" => id, "kind" => "exunit", "suite" => "unit",
        "test" => "test/foo_test.exs::writes a header", "base" => base}
      %{"id" => id, "kind" => "exunit", "suite" => "unit",
        "ac" => "EXP-1/AC-2", "base" => base}

  ## What it guarantees

    * **The base commit's tests.** The project's `test/` tree is taken from the
      base commit (`git archive <base> -- <project>/test`) into a temporary
      overlay outside the workspace; the candidate's code and the rest of its
      project are symlinked beside it. Edits the agent made to test files, the
      test helper or support files do not change what runs. The rest of the
      project, including `mix.exs` and `config`, comes from the candidate, so a
      candidate's Mix configuration can still change how `mix test` runs (for
      example an alias named `test`).
    * **A new envelope path per run, outside the workspace.** The formatter
      writes to a fresh directory under the system temporary directory; a
      directory or file that already exists is refused and never read.
    * **The base file must exist.** If the test file, the test tree or its
      `test_helper.exs` is absent on the base commit, `results` is left out
      (the observation is then `unknown`).

  ## The limit

  The formatter runs in the same VM as the agent's code (`mix test`), so that
  code could write the envelope itself. That is the same limit every in-process
  check has; this check claims nothing more. The formatter is injected through
  a wrapper `test_helper.exs` in the overlay and writes the same envelope as
  `AshAcceptance.ExUnitFormatter` without requiring the project under test to
  depend on `ash_acceptance`.
  """

  alias Harness.Execution.ChildEnv
  alias Harness.Mission.Checks

  @cap_s 900
  @formatter_file "harness_mission_exunit_formatter.ex"
  @formatter_source File.read!(Path.expand("../../../priv/exunit_formatter.exs", __DIR__))
  @external_resource Path.expand("../../../priv/exunit_formatter.exs", __DIR__)

  @doc "Run the ExUnit check `spec` in `worktree`; returns the `test` check record."
  @spec run(String.t(), map()) :: map()
  def run(worktree, spec) do
    worktree = Path.expand(worktree)
    id = spec["id"] || "exunit"
    command = command_text(spec)

    case execute(worktree, spec) do
      {:ok, exit, out, results} -> record(id, command, exit, out, results)
      {:unknown, why} -> record(id, command, 1, why, nil)
    end
  rescue
    e ->
      record(
        spec["id"] || "exunit",
        command_text(spec),
        1,
        "the ExUnit check could not run: " <> Exception.message(e),
        nil
      )
  end

  defp record(id, command, exit, out, results) do
    base = %{
      "id" => id,
      "kind" => "test",
      "command" => command,
      "exit" => exit,
      "output" => Checks.output(out)
    }

    if is_map(results), do: Map.put(base, "results", results), else: base
  end

  defp command_text(spec) do
    case selector(spec) do
      {:ok, {:file, file}} -> "mix test #{file} --formatter HarnessMissionExUnitFormatter"
      {:ok, {:ac, ac}} -> "mix test --only ac:#{ac} --formatter HarnessMissionExUnitFormatter"
      _ -> "mix test --formatter HarnessMissionExUnitFormatter"
    end
  end

  defp execute(worktree, spec) do
    with {:ok, suite} <- suite(spec),
         {:ok, selector} <- selector(spec),
         {:ok, mixdir, mix_rel} <- mix_dir(worktree),
         {:ok, base} <- base(spec),
         {:ok, root} <- new_run_dir(worktree) do
      try do
        run_in_overlay(worktree, spec, mixdir, mix_rel, suite, selector, base, root)
      after
        File.rm_rf(root)
      end
    end
  end

  defp suite(%{"suite" => suite}) when is_binary(suite) and suite != "", do: {:ok, suite}
  defp suite(_spec), do: {:unknown, "the ExUnit check needs its suite"}

  defp selector(%{"test" => test}) when is_binary(test) do
    case String.split(test, "::", parts: 2) do
      [file, name] when file != "" and name != "" ->
        if safe_test_file?(file),
          do: {:ok, {:file, file}},
          else: {:unknown, "the ExUnit test file must be a relative path under test/"}

      _other ->
        {:unknown, "the ExUnit test must be file::test name"}
    end
  end

  defp selector(%{"ac" => ac}) when is_binary(ac) and ac != "", do: {:ok, {:ac, ac}}

  defp selector(_spec),
    do: {:unknown, "the ExUnit check needs a test (file::test name) or an ac tag"}

  defp safe_test_file?("test/" <> rest = file) do
    rest != "" and not String.starts_with?(rest, "/") and
      Enum.all?(Path.split(file), fn segment -> segment not in ["..", "."] end)
  end

  defp safe_test_file?(_file), do: false

  defp mix_dir(worktree) do
    case Harness.Action.Run.app_dir(worktree) do
      {:ok, rel} ->
        dir = if rel == ".", do: worktree, else: Path.join(worktree, rel)

        if File.regular?(Path.join(dir, "mix.exs")),
          do: {:ok, dir, rel},
          else: {:unknown, "no Mix project was found in the worktree"}

      {:error, _reason} ->
        {:unknown, "no Mix project was found in the worktree"}
    end
  end

  defp base(%{"base" => base}) when is_binary(base) and base != "" do
    if String.starts_with?(base, "-"),
      do: {:unknown, "the base commit is not a revision"},
      else: {:ok, base}
  end

  defp base(_spec),
    do: {:unknown, "no base commit was given, so the committed test file cannot be read"}

  # A fresh directory, outside the workspace; its existence means another run
  # made it (or a leftover is there), and a leftover envelope is never read.
  defp new_run_dir(worktree) do
    name =
      "harness-exunit-#{System.unique_integer([:positive])}-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

    root = Path.join(System.tmp_dir!(), name)
    expanded = Path.expand(root)

    cond do
      expanded == worktree or String.starts_with?(expanded, worktree <> "/") ->
        {:unknown, "the temporary directory would be inside the workspace"}

      File.exists?(root) ->
        {:unknown, "the checks envelope path already existed; a leftover file is not evidence"}

      true ->
        parent = Path.dirname(root)
        File.mkdir_p!(parent)

        case File.mkdir(root) do
          :ok ->
            envelope = Path.join(root, "checks.json")

            if File.exists?(envelope),
              do:
                {:unknown,
                 "the checks envelope path already existed; a leftover file is not evidence"},
              else: {:ok, root}

          {:error, _} ->
            {:unknown,
             "the checks envelope path already existed; a leftover file is not evidence"}
        end
    end
  end

  defp run_in_overlay(worktree, spec, mixdir, mix_rel, suite, selector, base_rev, root) do
    envelope = Path.join(root, "checks.json")
    repo_test = if mix_rel == ".", do: "test", else: Path.join(mix_rel, "test")

    with {:ok, extract} <- extract_base_test_tree(worktree, root, base_rev, repo_test),
         base_test_dir = Path.join(extract, repo_test),
         :ok <- check_base_test_tree(base_test_dir, selector),
         {:ok, overlay} <- build_overlay(root, mixdir, mix_rel, base_test_dir),
         {:ok, args} <- run_args(selector) do
      args =
        args ++
          ["--formatter", "ExUnit.CLIFormatter", "--formatter", "HarnessMissionExUnitFormatter"]

      shell_command = Enum.map_join(["mix" | args], " ", &quote_shell/1)

      full =
        "cd #{quote_shell(overlay)} 2>/dev/null && timeout -k 10 #{@cap_s} sh -c #{quote_shell(shell_command)} 2>&1"

      before = File.exists?(envelope)

      closed_opts =
        if spec["__closed_view"] in [true, "closed", :closed],
          do: [closed_view: true, worktree: worktree, extra_writable: [root]],
          else: []

      case System.cmd("/bin/sh", ["-c", full],
             env:
               ChildEnv.for_child(
                 [
                   allowed: allowed_env(spec),
                   extra: [
                     {"ASH_ACCEPTANCE_CHECKS_OUT", envelope},
                     {"ASH_ACCEPTANCE_SUITE", suite}
                   ]
                 ] ++ closed_opts
               ),
             stderr_to_stdout: true
           ) do
        {out, exit} ->
          results =
            if not before and File.exists?(envelope) do
              case AshAcceptance.Checks.load(envelope) do
                {:ok, envelope_map} -> envelope_map
                {:error, _reason} -> nil
              end
            end

          {:ok, exit, out, results}
      end
    end
  rescue
    e -> {:unknown, "the ExUnit check could not prepare its overlay: " <> Exception.message(e)}
  end

  defp allowed_env(spec) do
    spec["env"] |> List.wrap() |> Enum.filter(&is_binary/1)
  end

  defp extract_base_test_tree(worktree, root, base_rev, repo_test) do
    case Harness.Execution.WorkspaceGit.run(worktree, [
           "archive",
           "--format=tar",
           base_rev,
           "--",
           repo_test
         ]) do
      {:ok, tar} when byte_size(tar) > 0 ->
        tar_file = Path.join(root, "base.tar")
        extract = Path.join(root, "base")
        File.write!(tar_file, tar)
        File.mkdir_p!(extract)

        case System.cmd("tar", ["-xf", tar_file, "-C", extract], stderr_to_stdout: true) do
          {_out, 0} -> {:ok, extract}
          {_out, code} -> {:unknown, "the base test tree could not be read (tar exited #{code})"}
        end

      _other ->
        {:unknown, "the base commit has no test directory (#{repo_test}) to run as committed"}
    end
  end

  defp check_base_test_tree(base_test_dir, selector) do
    helper = Path.join(base_test_dir, "test_helper.exs")

    cond do
      not File.regular?(helper) ->
        {:unknown, "the base test tree has no test_helper.exs to run as committed"}

      match?({:file, _}, selector) ->
        {:file, file} = selector
        inside = String.replace_prefix(file, "test/", "")

        if File.regular?(Path.join(base_test_dir, inside)),
          do: :ok,
          else: {:unknown, "the test file #{file} is not committed on the base commit"}

      true ->
        if File.dir?(base_test_dir) and File.ls!(base_test_dir) != [],
          do: :ok,
          else: {:unknown, "the base commit has no test files to run"}
    end
  end

  # The overlay is a mix project directory outside the workspace: the candidate's
  # project entries are symlinked beside the base commit's test tree, with a
  # wrapper test_helper that loads the injected formatter and then the base helper.
  defp build_overlay(root, mixdir, mix_rel, base_test_dir) do
    overlay_parent = Path.join(root, "overlay-root")
    overlay = Path.join(overlay_parent, Path.basename(mixdir))
    File.mkdir_p!(overlay)

    if mix_rel != "." do
      source_parent = Path.dirname(mixdir)

      for entry <- File.ls!(source_parent),
          entry != Path.basename(mixdir) and entry != ".git" do
        File.ln_s!(Path.join(source_parent, entry), Path.join(overlay_parent, entry))
      end
    end

    for entry <- File.ls!(mixdir), entry != "test" do
      File.ln_s!(Path.join(mixdir, entry), Path.join(overlay, entry))
    end

    overlay_test = Path.join(overlay, "test")
    File.mkdir_p!(overlay_test)

    for entry <- File.ls!(base_test_dir), entry != "test_helper.exs" do
      File.ln_s!(Path.join(base_test_dir, entry), Path.join(overlay_test, entry))
    end

    File.ln_s!(
      Path.join(base_test_dir, "test_helper.exs"),
      Path.join(overlay_test, "base_test_helper.exs")
    )

    File.write!(
      Path.join(overlay_test, "test_helper.exs"),
      """
      Code.require_file("#{@formatter_file}", __DIR__)
      Code.require_file("base_test_helper.exs", __DIR__)
      """
    )

    File.write!(Path.join(overlay_test, @formatter_file), @formatter_source)
    {:ok, overlay}
  end

  defp run_args({:file, file}), do: {:ok, ["test", file]}
  defp run_args({:ac, ac}), do: {:ok, ["test", "--only", "ac:" <> ac]}

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"
end
