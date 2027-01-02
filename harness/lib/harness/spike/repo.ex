# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Spike.Repo do
  @moduledoc """
  Throwaway spike for `ash_repo`: a repository declaration and named operations over the
  harness's existing Drive machinery (`docs/design/ash-repo-spike.md`).

  The declaration lives at `.harness/repo.json` in a real checkout:

      {
        "provider": "github",
        "org": "example",
        "repo": "task-repo",
        "default_branch": "main",
        "gate": "mix test"
      }

  The environment contract is the existing `harness.repo.yml`
  (`Harness.Drive.Contract`), read from the same checkout. The declaration carries the
  repository's gate: `change.open/3` refuses a task whose `test:` disagrees with it.

  Operations are named for the caller and return plain data; no agent calls git. The
  spike maps `change.rebase` onto `Harness.Drive.land/2` (rebase, gates, branch advance
  and receipt), `change.open` onto `Harness.Drive.submit/2`, and `promote` onto an
  injected forge sink that records a pull-request request. Promotion never merges and
  makes no forge call itself.
  """

  alias Harness.Drive
  alias Harness.Drive.{Contract, Task}
  alias Harness.Drive.Landing, as: Receipt
  alias Harness.Execution.{Identity, Run}
  alias Harness.Mission.{Checks, Workspace}

  @declaration ".harness/repo.json"
  @providers ["github", "forgejo"]
  @owner Identity.owner_actor()

  defmodule Change do
    @moduledoc "An opened change: a submitted run and its task checkout."
    @type t :: %__MODULE__{}

    defstruct [
      :repo,
      :run_id,
      :workspace_id,
      :path,
      :base,
      :task_text,
      :task,
      :accepted_digest,
      :default_branch
    ]
  end

  defmodule Landing do
    @moduledoc "A landed change returned by `change_rebase/3`."
    @type t :: %__MODULE__{}

    defstruct [:change, :commit, :branch, :receipt]
  end

  defmodule PromoteRequest do
    @moduledoc "A pull-request request for a forge sink; never a merge."
    defstruct [
      :provider,
      :repository,
      :base,
      :head,
      :source_branch,
      :commit,
      :run_id,
      :title,
      :body,
      :merge
    ]
  end

  defstruct [:checkout, :provider, :org, :repository, :default_branch, :gate, :contract]

  @type t :: %__MODULE__{
          checkout: String.t(),
          provider: String.t(),
          org: String.t(),
          repository: String.t(),
          default_branch: String.t(),
          gate: String.t(),
          contract: map() | nil
        }

  @doc "The declaration path inside a checkout."
  @spec declaration_path(String.t()) :: String.t()
  def declaration_path(checkout), do: Path.join(checkout, @declaration)

  @doc """
  Read the repository declaration and its environment contract from a real checkout.
  """
  @spec load(String.t()) :: {:ok, t()} | {:error, String.t()}
  def load(checkout) when is_binary(checkout) do
    checkout = Path.expand(checkout)

    with {:ok, raw} <- read_declaration(checkout),
         {:ok, data} <- decode(raw),
         :ok <- validate(data),
         {:ok, contract} <- load_contract(checkout) do
      {:ok,
       %__MODULE__{
         checkout: checkout,
         provider: data["provider"],
         org: data["org"],
         repository: data["repo"],
         default_branch: data["default_branch"],
         gate: data["gate"],
         contract: contract
       }}
    end
  end

  @doc """
  `change.open`: submit a task for the repository and return its change handle.
  The task's test command must match the declaration's gate.
  """
  @spec open_change(t(), String.t(), keyword()) :: {:ok, Change.t()} | {:error, term()}
  def open_change(%__MODULE__{} = repo, task_text, opts \\ []) when is_binary(task_text) do
    with {:ok, task} <- Task.parse(task_text),
         :ok <- check_code_task(task),
         :ok <- check_gate(task, repo),
         {:ok, %{run_id: run_id}} <- submit(repo, task_text, opts) do
      run = Ash.get!(Run, run_id, actor: @owner)
      workspace = Ash.get!(Workspace, run.subject_id, actor: @owner)

      {:ok,
       %Change{
         repo: repo,
         run_id: run_id,
         workspace_id: workspace.id,
         path: workspace.path,
         base: workspace.base,
         task_text: task_text,
         task: task,
         default_branch: repo.default_branch
       }}
    end
  end

  @doc """
  Record an acceptance for a change through Drive's existing acceptance path.
  """
  @spec accept_change(Change.t(), keyword()) :: {:ok, Change.t()} | {:error, term()}
  def accept_change(%Change{} = change, opts \\ []) do
    with {:ok, digest} <- acceptance_digest(change, opts[:digest]) do
      case Drive.decide(change.run_id, :accept,
             digest: digest,
             signature: opts[:signature],
             actor: opts[:actor] || @owner
           ) do
        {:ok, _run} -> {:ok, %{change | accepted_digest: digest}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  `change.rebase`: land the accepted change through `Drive.land/2` (rebase, gates,
  branch advance and receipt), using the declaration's default branch.
  """
  @spec change_rebase(t(), Change.t(), keyword()) ::
          {:ok, Landing.t()}
          | {:conflict, map()}
          | {:gate, map()}
          | {:busy, map()}
          | {:error, String.t()}
  def change_rebase(%__MODULE__{} = repo, %Change{} = change, opts \\ []) do
    with :ok <- check_declaration(repo, change.repo, "change"),
         :ok <- check_requested_branch(repo, opts),
         land_opts =
           opts
           |> Keyword.put(:task, change.task_text)
           |> Keyword.put(:base_branch, repo.default_branch),
         {:ok, %{commit: commit, branch: branch}} <- Drive.land(change.run_id, land_opts),
         :ok <- check_landed_branch(repo, branch),
         {:ok, receipt} <- receipt_for(change, commit),
         :ok <- check_receipt_branch(repo, receipt) do
      {:ok, %Landing{change: change, commit: commit, branch: branch, receipt: receipt}}
    else
      {:conflict, info} -> {:conflict, info}
      {:gate, info} -> {:gate, info}
      {:busy, info} -> {:busy, info}
      {:error, reason} -> {:error, reason}
      other -> other
    end
  end

  @doc """
  `gate.run`: run the declared repository gate in a checkout directory.
  """
  @spec gate_run(t(), String.t()) :: {:ok, map()} | {:error, term()}
  def gate_run(%__MODULE__{gate: gate}, dir) when is_binary(dir) do
    case Checks.run(dir, [%{"id" => "repo-gate", "kind" => "command", "command" => gate}]) do
      [%{"exit" => 0} = result] ->
        {:ok, result}

      [%{"exit" => exit} = result] when is_integer(exit) ->
        {:error, %{exit: exit, output: result["output"]}}

      [%{"error" => reason}] ->
        {:error, reason}

      other ->
        {:error, {:unexpected_gate_result, other}}
    end
  end

  @doc """
  `promote`: build a pull-request request for a landed change and hand it to the
  injected forge sink. Never merges, never pushes, never opens a real PR.
  """
  @spec promote(t(), Landing.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def promote(repo, landing, opts \\ [])

  def promote(%__MODULE__{} = repo, %Landing{change: %Change{repo: change_repo}} = landing, opts) do
    with :ok <- check_declaration(repo, change_repo, "landing"),
         {:ok, receipt} <- verified_receipt(landing),
         :ok <- check_landed_branch(repo, landing.branch),
         :ok <- check_receipt_branch(repo, receipt),
         {:ok, forge} <- forge_sink(opts[:forge]) do
      change = landing.change

      request = %PromoteRequest{
        provider: repo.provider,
        repository: "#{repo.org}/#{repo.repository}",
        base: repo.default_branch,
        head: "harness/promote-" <> String.slice(change.run_id, 0, 8),
        source_branch: landing.branch,
        commit: landing.commit,
        run_id: change.run_id,
        title: title(change),
        body: body(change, landing, receipt),
        merge: false
      }

      case forge.(request) do
        {:ok, response} -> {:ok, %{request: request, response: response, merged: false}}
        {:error, reason} -> {:error, "forge sink refused the request: #{inspect(reason)}"}
        other -> {:error, "forge sink returned an unexpected value: #{inspect(other)}"}
      end
    end
  end

  def promote(_repo, _not_landed, _opts),
    do: {:error, "promote requires a landed change"}

  # --- declaration helpers ----------------------------------------------------------------

  defp read_declaration(checkout) do
    path = declaration_path(checkout)

    case File.read(path) do
      {:ok, raw} -> {:ok, raw}
      {:error, reason} -> {:error, "cannot read #{@declaration}: #{:file.format_error(reason)}"}
    end
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = data} ->
        {:ok, data}

      {:ok, _} ->
        {:error, "the repo declaration must be a JSON object"}

      {:error, error} ->
        {:error, "the repo declaration is not valid JSON: #{Exception.message(error)}"}
    end
  end

  defp validate(data) do
    required = ~w(provider org repo default_branch gate)

    missing =
      Enum.filter(required, fn key ->
        not is_binary(data[key]) or data[key] == ""
      end)

    cond do
      missing != [] ->
        {:error, "the repo declaration is missing: " <> Enum.join(missing, ", ")}

      data["provider"] not in @providers ->
        {:error,
         "unsupported provider #{inspect(data["provider"])}; allowed: #{Enum.join(@providers, ", ")}"}

      true ->
        :ok
    end
  end

  defp load_contract(checkout) do
    case Contract.load(checkout) do
      {:ok, contract} ->
        {:ok, contract}

      :none ->
        {:ok, nil}

      {:error, reasons} ->
        {:error, "the environment contract is invalid: " <> Enum.join(reasons, "; ")}
    end
  end

  # --- operation helpers ------------------------------------------------------------------

  defp check_code_task(%{read_only: true}) do
    {:error, "the spike handles code changes only; read-only tasks have no change"}
  end

  defp check_code_task(%{}), do: :ok

  defp check_gate(%{test: test}, %__MODULE__{gate: gate}) do
    if test == gate do
      :ok
    else
      {:error,
       "the task test command must match the repository gate #{inspect(gate)}, got #{inspect(test)}"}
    end
  end

  defp submit(repo, task_text, opts) do
    opts = Keyword.put(opts, :repo, repo.checkout)

    case Drive.submit(task_text, opts) do
      {:ok, %{run_id: _} = result} -> {:ok, result}
      {:error, reasons} -> {:error, reasons}
      other -> {:error, other}
    end
  end

  defp acceptance_digest(_change, digest) when is_binary(digest), do: {:ok, digest}

  defp acceptance_digest(change, nil) do
    case Drive.diff(change.run_id) do
      {:ok, %{digest: digest}} -> {:ok, digest}
      {:error, reason} -> {:error, reason}
    end
  end

  defp verified_receipt(%Landing{change: %Change{run_id: run_id}, commit: commit}) do
    case Enum.find(Receipt.for_run(run_id), &(&1.landed_commit == commit)) do
      nil -> {:error, "no landing receipt matches commit #{commit}"}
      receipt -> {:ok, receipt}
    end
  end

  @declaration_fields [:checkout, :provider, :org, :repository, :default_branch]

  defp complete_declaration?(%__MODULE__{} = repo) do
    Enum.all?(@declaration_fields, fn field ->
      case Map.get(repo, field) do
        value when is_binary(value) and value != "" -> true
        _ -> false
      end
    end)
  end

  defp complete_declaration?(_other), do: false

  defp same_declaration?(%__MODULE__{} = a, %__MODULE__{} = b) do
    complete_declaration?(a) and complete_declaration?(b) and
      Enum.all?(@declaration_fields, fn field ->
        Map.get(a, field) == Map.get(b, field)
      end)
  end

  defp same_declaration?(_a, _b), do: false

  defp check_declaration(repo, other, noun) do
    cond do
      not complete_declaration?(repo) or not complete_declaration?(other) ->
        {:error, "the repository declaration is missing a required field"}

      same_declaration?(repo, other) ->
        :ok

      true ->
        {:error, "the #{noun} belongs to another repository declaration"}
    end
  end

  defp check_requested_branch(repo, opts) do
    requested = Keyword.get(opts, :base_branch, repo.default_branch)

    if requested == repo.default_branch do
      :ok
    else
      {:error,
       "a change can land only on the declared default branch #{repo.default_branch}, not #{requested}"}
    end
  end

  defp check_landed_branch(repo, branch) do
    if branch == repo.default_branch do
      :ok
    else
      {:error,
       "the landing branch #{branch} is not the declared default branch #{repo.default_branch}"}
    end
  end

  defp check_receipt_branch(repo, receipt) do
    if receipt.branch == repo.default_branch do
      :ok
    else
      {:error,
       "the landing receipt's branch #{receipt.branch} is not the declared default branch #{repo.default_branch}"}
    end
  end

  defp receipt_for(%Change{run_id: run_id}, commit) do
    case Receipt.for_run(run_id) do
      [receipt | _] when receipt.landed_commit == commit ->
        {:ok, receipt}

      [_ | _] ->
        {:error, "the landing receipt does not match the landed commit #{commit}"}

      [] ->
        {:error, "no landing receipt was recorded for run #{run_id}"}
    end
  end

  defp forge_sink(fun) when is_function(fun, 1), do: {:ok, fun}

  defp forge_sink(_),
    do: {:error, "promote requires a forge sink; no forge call is made by the spike"}

  defp title(%Change{task: task, run_id: run_id}) do
    cond do
      is_binary(task.title) and task.title != "" ->
        task.title

      true ->
        task.goal
        |> String.split("\n", trim: true)
        |> List.first()
        |> to_string()
        |> String.slice(0, 72)
        |> case do
          "" -> "Change " <> run_id
          text -> text
        end
    end
  end

  defp body(
         %Change{run_id: run_id, task: task},
         %Landing{commit: commit, branch: branch},
         receipt
       ) do
    """
    #{task.goal}

    Run: #{run_id}
    Accepted commit: #{receipt.accepted_commit}
    Landed commit: #{commit} on #{branch}
    Gate: #{receipt.gate}; base gate: #{receipt.base_gate}
    """
    |> String.trim()
  end
end
