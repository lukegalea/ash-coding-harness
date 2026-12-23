defmodule Harness.Drive.Contract do
  @moduledoc """
  A repository's environment contract (`harness.repo.yml` at its top level): the `prepare`
  command and the `ready` check the harness runs in a fresh checkout before an agent starts, so
  the agent never bootstraps (design `2026-12-23-work-repo-governance.md`, issue #171).

      prepare: bin/prepare
      ready: bin/prepare --ready
      timeout: 600

  Keys:

    * `prepare`: the command run once in the checkout (outside the agent's tools) after the
      worktree is made. Optional: a repository without one relies on Drive's default setup
      (`mix deps.get` for a Mix project).
    * `ready`: a one-line command whose success (exit 0) is the verdict, in the SetupBench
      sense: provision first, check, then hand over. A failing check refuses the submit and
      names it.
    * `timeout`: whole seconds for either command (1 to 86400, default 600).

  Both ride the same rules as a task's `setup` (`Harness.Drive.Setup`): the checkout must stay
  clean of files git does not ignore, and the environment drops the bench driver's variables.
  """

  alias Harness.Drive.{Checkout, Setup}

  @keys ~w(prepare ready timeout)
  @contract_file "harness.repo.yml"
  @max_timeout_s 86_400
  @default_timeout 600

  @type t :: %{
          prepare: String.t() | nil,
          ready: String.t() | nil,
          timeout: pos_integer()
        }

  @doc "The contract's file name at a repository's top level."
  @spec file_name() :: String.t()
  def file_name, do: @contract_file

  @doc "The default timeout either contract command runs under."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc """
  Read the contract of the repository at `dir`. `{:ok, t()}` when the file exists and parses,
  `:none` when there is no contract file, `{:error, reasons}` for a malformed one.
  """
  @spec load(String.t()) :: {:ok, t()} | :none | {:error, [String.t()]}
  def load(dir) do
    path = Path.join(dir, @contract_file)

    case File.read(path) do
      {:ok, text} -> parse(text)
      {:error, :enoent} -> :none
      {:error, reason} -> {:error, ["cannot read #{path}: #{:file.format_error(reason)}"]}
    end
  end

  @doc """
  Parse contract text. `{:error, reasons}` lists every problem, so the repository fixes them in
  one pass — the same contract as `Harness.Drive.Task.parse/1`.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, [String.t()]}
  def parse(text) when is_binary(text) do
    case fields(text) do
      {:ok, fields} ->
        contract = %{
          prepare: scalar(fields["prepare"]),
          ready: scalar(fields["ready"]),
          timeout: timeout(fields["timeout"])
        }

        problems =
          Enum.reject(
            [
              unknown_keys(fields),
              timeout_problems(contract.timeout),
              if(contract.prepare == nil and contract.ready == nil,
                do: "at least one of prepare or ready is required",
                else: nil
              )
            ],
            &is_nil/1
          )

        if problems == [] do
          {:ok, Map.update!(contract, :timeout, &(&1 || @default_timeout))}
        else
          {:error, problems}
        end

      {:error, reasons} ->
        {:error, reasons}
    end
  end

  @doc """
  Run the contract in a fresh checkout `dir`: `prepare` first (when declared), then the `ready`
  check. `:ok` when the checkout answers ready; `{:error, reason}` with the failing command
  named and the tail of its output — the design's `env_blocked` end, at submit time.
  """
  @spec provision(t(), String.t()) :: :ok | {:error, String.t()}
  def provision(contract, dir) do
    with :ok <- maybe_prepare(contract.prepare, dir, contract.timeout) do
      ready(contract.ready, dir, contract.timeout)
    end
  end

  defp maybe_prepare(nil, _dir, _timeout), do: :ok

  defp maybe_prepare(command, dir, timeout) do
    case Setup.run(dir, command, timeout) do
      :ok -> clean(dir, "prepare")
      {:error, reason} -> {:error, "prepare failed: " <> reason}
    end
  end

  defp ready(nil, _dir, _timeout), do: :ok

  defp ready(command, dir, timeout) do
    case Setup.run(dir, command, timeout) do
      :ok -> clean(dir, "the ready check")
      {:error, reason} -> {:error, "the ready check failed: " <> reason}
    end
  end

  defp clean(dir, what) do
    case Checkout.status(dir, nil) do
      {:ok, ""} ->
        :ok

      {:ok, listed} ->
        {:error,
         "#{what} changed files git does not ignore, which would count as the run's changes: " <>
           (listed |> String.split("\n", trim: true) |> Enum.join(", "))}

      {:error, reason} ->
        {:error, "cannot read the checkout's status after #{what}: #{reason}"}
    end
  end

  # Field parsing is the same one-level shape as Drive.Task: `key: value` at column 0, blank
  # lines and `#` comments skipped, anything else refused.
  defp fields(text) do
    {fields, extra} =
      text
      |> String.split("\n")
      |> Enum.reduce({%{}, []}, fn line, {fields, extra} ->
        cond do
          String.match?(line, ~r/^[a-z_]+: /) ->
            [key, value] = String.split(line, ": ", parts: 2)
            {Map.put(fields, key, String.trim(value)), extra}

          String.trim(line) == "" or String.starts_with?(line, "#") ->
            {fields, extra}

          String.trim(line) != "" ->
            {fields, extra ++ [String.trim(line)]}

          true ->
            {fields, extra}
        end
      end)

    case extra do
      [] -> {:ok, fields}
      _ -> {:error, ["unknown or malformed lines: " <> Enum.join(extra, " | ")]}
    end
  end

  defp unknown_keys(fields) do
    case Map.keys(fields) -- @keys do
      [] -> nil
      unknown -> "unknown keys: " <> Enum.join(unknown, ", ")
    end
  end

  defp scalar(nil), do: nil
  defp scalar(""), do: nil
  defp scalar(v) when is_binary(v), do: v

  defp timeout(nil), do: nil
  defp timeout(""), do: nil

  defp timeout(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} when n in 1..@max_timeout_s -> n
      _ -> {:error, "timeout must be a whole number of seconds, 1 to #{@max_timeout_s}"}
    end
  end

  defp timeout_problems({:error, reason}), do: reason
  defp timeout_problems(_), do: nil
end
