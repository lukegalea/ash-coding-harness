defmodule Harness.Work.GitHubAccess do
  @moduledoc """
  Host configuration shared by the read-only GitHub commands.

  Configuration lives in `config :harness, :github_work`:

    * `repos` - the allow-list of `OWNER/REPO` strings; an empty list permits none.
    * `token` - the read-only token read by `config/runtime.exs` from
      `HARNESS_GITHUB_WORK_TOKEN`; unset means "not configured". The token is never
      an argument, printed, or included in an error.
    * `overrides` - optional label-to-state table for GitHub issue state.

  Reads use the owner actor and `context: %{execution_context: :live}`; the token
  itself lives on `AshOperationsGithub.Transport`, never in a request parameter.
  """

  alias Harness.Execution.Identity

  @repo_pattern ~r/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/

  @doc "Validates `repo`, its allow-list entry and the token configuration."
  @spec prepare(String.t()) :: {:ok, String.t(), String.t()} | {:error, String.t()}
  def prepare(repo) when is_binary(repo) do
    with :ok <- validate_repo(repo),
         :ok <- configured?(),
         :ok <- allowed_repo(repo) do
      {:ok, owner(repo), name(repo)}
    end
  end

  def prepare(_other), do: {:error, "repository must be OWNER/REPO"}

  @doc "The options every GitHub work read carries."
  @spec read_opts(keyword()) :: keyword()
  def read_opts(opts \\ []) do
    Keyword.merge(
      [actor: Identity.owner_actor(), context: %{execution_context: :live}],
      opts
    )
  end

  @doc "Adapter decode config for `repo`."
  @spec adapter_config(String.t()) :: map()
  def adapter_config(repo) do
    work_overrides = config_value(github_work(), :overrides)
    adapter_overrides = config_value(Harness.Work.Intake.config("github"), :overrides)
    %{project: repo, overrides: work_overrides || adapter_overrides || %{}}
  end

  @doc "A safe, token-free description of a read error."
  @spec error_reason(term()) :: String.t()
  def error_reason({:page_cap, operation, cap}),
    do: "GitHub read stopped: page cap reached for #{operation} after #{cap} pages"

  def error_reason(:not_configured), do: "not configured"

  def error_reason(error) do
    case AshOperations.Error.unwrap(error) do
      %{reason: :not_configured} -> "not configured"
      %{reason: :rate_limited} -> "GitHub rate limited"
      %{reason: :forbidden} -> "GitHub forbidden"
      %{reason: :unauthorized} -> "GitHub unauthorized"
      %{reason: reason} -> "GitHub read failed: #{short_reason(reason)}"
      nil -> "GitHub read failed: #{short_reason(error)}"
    end
  end

  defp short_reason(:not_configured), do: "not configured"
  defp short_reason(:rate_limited), do: "rate limited"
  defp short_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp short_reason(%{reason: reason}), do: short_reason(reason)
  defp short_reason(%{status: status}) when is_integer(status), do: "HTTP #{status}"
  defp short_reason({status, _body}) when is_integer(status), do: "HTTP #{status}"
  defp short_reason(reason) when is_binary(reason), do: String.slice(reason, 0, 80)
  defp short_reason(_reason), do: "request failed"

  @doc "A plain text form of a reason."
  @spec reason_text(term()) :: String.t()
  def reason_text(reason) when is_binary(reason), do: reason
  def reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  def reason_text(reason), do: inspect(reason)

  defp validate_repo(repo) do
    if Regex.match?(@repo_pattern, repo),
      do: :ok,
      else: {:error, "repository must be OWNER/REPO"}
  end

  defp allowed_repo(repo) do
    repos =
      case config_value(github_work(), :repos) ||
             config_value(Harness.Work.Intake.config("github"), :repos) do
        list when is_list(list) -> Enum.map(list, &to_string/1)
        _ -> []
      end

    if repo in repos, do: :ok, else: {:error, "repository not allowed: #{repo}"}
  end

  defp configured? do
    token = config_value(github_work(), :token) || transport_token()
    if is_binary(token) and String.trim(token) != "", do: :ok, else: {:error, "not configured"}
  end

  defp transport_token do
    case Application.get_env(:ash_operations_github, AshOperationsGithub.Transport) do
      config when is_list(config) -> Keyword.get(config, :token)
      config when is_map(config) -> Map.get(config, :token) || Map.get(config, "token")
      _ -> nil
    end
  end

  defp github_work do
    case Application.get_env(:harness, :github_work) do
      map when is_map(map) -> map
      list when is_list(list) -> Map.new(list)
      _ -> %{}
    end
  end

  defp config_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp config_value(_map, _key), do: nil

  defp owner(repo), do: repo |> String.split("/", parts: 2) |> hd()
  defp name(repo), do: repo |> String.split("/", parts: 2) |> Enum.at(1)
end
