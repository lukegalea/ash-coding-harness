defmodule Harness.Introspection do
  @moduledoc """
  The five native introspection surfaces (programme direction item 6):
  read-only projections of what this BEAM already knows, exposed as Run
  actions. No daemon, no second node: the run's own loaded registry IS the
  source, and the registry tables are read straight out of the store.

  * `describe_resource/3` — fields, relationships and actions with their
    input contracts: the in-process mirror of the daemon's `ash_describe`
    card (it calls the vendor's pure `AshAgentTools.Describe` projections,
    so the two surfaces cannot drift).
  * `explain_policy/3` — the authorization policies that apply to one
    field, in the human-readable form of the daemon's `ash_forbidden`
    card, focused on the named field.
  * `actions_catalog/1` — every action of every loaded resource with a
    one-line contract: the finite typed candidate set a decision model
    chooses from.
  * `runtime_probe/1` — a bounded read-only health snapshot of this BEAM:
    system, loaded registry, oban queue counts, the daemon registry.
  * `context_packet/1` — one packed bundle of the run's own world: run
    state, pinned agent version, mission, workspace, registry size, recent
    steps, recent tool calls.

  Pure by the workbench gates doctrine: every function only reads — the
  loaded registry (`Ash.Resource.Info` over the modules this BEAM has
  compiled), application config, registry tables (`Ash.read` with
  authorization off), and VM facts. Nothing here writes: the `Harness.ToolCall`
  journal row for a call is recorded by the Run action
  (`Harness.Introspection.Actions`), never here.

  Every public function returns `{:ok, term} | {:error, String.t()}` where
  the term is a plain map (atom keys where the source uses them); the
  action layer JSON-encodes it. None raises: a section that cannot be
  read degrades to a `:unavailable` marker instead of failing the packet.
  """

  alias Harness.{Execution, Mission}

  require Ash.Query

  @typedoc "A plain, encodable payload map or a human-readable error."
  @type result() :: {:ok, map()} | {:error, String.t()}

  @doc """
  Describes a resource (or one of its actions) from the run's own loaded
  registry: the same report the daemon's `ash_describe` card serves,
  computed in-process.

  `run` is the run that asked (a `Harness.Execution.Run` record, a run id,
  or `nil`); it is accepted for a uniform surface signature — the registry
  is a property of the BEAM, not of the run's row.

  `module_name` is a resource module name (string or atom). With an
  `action` name the single action's full input contract is returned
  instead of the resource overview.
  """
  @spec describe_resource(term(), module() | String.t(), atom() | String.t() | nil) ::
          result()
  def describe_resource(_run, module_name, action \\ nil) do
    try do
      with {:ok, resource} <- resolve_resource(module_name) do
        payload =
          case action do
            nil ->
              # The vendor's Describe is written against older ash: under
              # ash 3.37 `Info.short_name` comes back as a lowercase atom
              # (`:note`). The contracted shape is the module's own last
              # segment as a string; normalize here, never in vendor/.
              AshAgentTools.Describe.describe_resource(resource)
              |> Map.put(:short_name, resource |> Module.split() |> List.last())

            name ->
              AshAgentTools.Describe.describe_action(resource, name)
          end

        {:ok, payload}
      else
        {:error, reason} -> {:error, reason}
      end
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  @doc """
  The authorization policies that apply to one field of a resource: the
  resource's policies, the field policies touching the field, and the
  general deny-by-default guidance, in the human-readable form the daemon's
  `ash_forbidden` card uses.
  """
  @spec explain_policy(term(), module() | String.t(), atom() | String.t()) :: result()
  def explain_policy(_run, module_name, field) do
    with {:ok, resource} <- resolve_resource(module_name),
         true <- field_exists?(resource, field_name(field)) do
      base = AshAgentTools.Forbidden.explain_forbidden(resource, nil)

      {:ok,
       base
       |> Map.put(:field, field_name(field))
       |> Map.put(
         :field_policies,
         Enum.filter(base.field_policies, fn policy ->
           field_name(field) in List.wrap(policy.fields)
         end)
       )}
    else
      {:error, reason} -> {:error, reason}
      false -> {:error, "#{module_name} has no field named #{inspect(field)}"}
    end
  end

  @doc """
  Every action of every loaded Ash resource with a one-line contract: the
  finite typed candidate set. Resources are keyed by module name; each
  entry carries the action's type, its first line of description, and the
  inputs the caller must supply.
  """
  @spec actions_catalog(term()) :: result()
  def actions_catalog(_run) do
    resources = introspectable_resources()

    entries =
      Enum.map(resources, fn resource ->
        actions =
          Enum.map(Ash.Resource.Info.actions(resource), fn action ->
            %{
              "name" => action.name,
              "type" => action.type,
              "description" => first_line(Map.get(action, :description)),
              "required" => required_inputs(action),
              "contract" => one_line_contract(action)
            }
          end)

        {AshAgentTools.Registry.module_name(resource), actions}
      end)

    {:ok,
     %{
       "resource_count" => length(resources),
       "action_count" => entries |> Enum.map(&length(elem(&1, 1))) |> Enum.sum(),
       "resources" => Map.new(entries)
     }}
  end

  @doc """
  A bounded read-only health snapshot of this BEAM: VM facts, the loaded
  registry, oban queue counts, and the daemon registry rows. Every section
  degrades to `:unavailable` (with the reason) instead of raising.
  """
  @spec runtime_probe(term()) :: result()
  def runtime_probe(_run) do
    {:ok,
     %{
       node: node(),
       beam: %{
         otp_release: :erlang.system_info(:otp_release),
         smp: :erlang.system_info(:smp_support),
         schedulers: :erlang.system_info(:schedulers),
         processes: length(:erlang.processes()),
         memory: memory_snapshot()
       },
       registry: registry_snapshot(),
       oban: oban_snapshot(),
       daemons: daemons_snapshot()
     }}
  end

  @doc """
  The packed context bundle for one run: its state, its pinned agent
  version, the mission and workspace it serves (when the run's subject is
  one), the loaded registry, its recent steps, and its recent tool calls.
  One call, deterministic shape, no side effects.
  """
  @spec context_packet(Execution.Run.record() | String.t() | nil) :: result()
  def context_packet(run) do
    run = load_run(run)

    {:ok,
     %{
       run: run_section(run),
       agent_version: agent_version_section(run),
       mission: mission_section(run),
       workspace: workspace_section(run),
       registry: registry_snapshot(),
       recent_steps: steps_section(run),
       tool_calls: tool_calls_section(run)
     }}
  end

  ## -- registry --------------------------------------------------------------

  # The resources the probe stands on: every resource of the domains this
  # app declares (`config :harness, ash_domains`), plus whatever else the
  # BEAM happens to have loaded (the vendor's own discovery). Loading is
  # deliberate: modules compile into this app, so a named domain's
  # resources are part of "the run's own registry" even before anything
  # queried them.
  defp introspectable_resources do
    declared =
      for domain <- Application.get_env(:harness, :ash_domains, [Harness.Domain]),
          loaded?(domain),
          resource <- Ash.Domain.Info.resources(domain) do
        resource
      end

    (declared ++ AshAgentTools.Registry.list_resources())
    |> Enum.uniq()
    |> Enum.map(&Code.ensure_loaded/1)
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&loaded?/1)
    |> Enum.sort()
  end

  defp loaded?(module) when is_atom(module), do: Code.ensure_loaded?(module)
  defp loaded?(_), do: false

  defp registry_snapshot do
    domains =
      ([Harness.Domain] ++ AshAgentTools.Registry.list_domains())
      |> Enum.uniq()
      |> Enum.map(&Code.ensure_loaded/1)
      |> Enum.map(&elem(&1, 1))
      |> Enum.filter(&loaded?/1)
      |> Enum.sort()

    resources = introspectable_resources()

    %{
      domain_count: length(domains),
      domains: Enum.map(domains, &AshAgentTools.Registry.module_name/1),
      resource_count: length(resources),
      resources: Enum.map(resources, &AshAgentTools.Registry.module_name/1)
    }
  end

  ## -- resolve ----------------------------------------------------------------

  # Resolves a caller-named module against the loaded registry. Loading a
  # compiled-but-unreferenced module of this app is faithful: the registry
  # is the app's code, and the daemon's own resolution only refuses modules
  # that are not Ash resources.
  defp resolve_resource(name) when is_binary(name) do
    resolve_resource(Module.concat([name]))
  end

  defp resolve_resource(name) when is_atom(name) and not is_nil(name) do
    case Code.ensure_loaded(name) do
      {:module, ^name} ->
        if function_exported?(name, :spark_is, 0) and name.spark_is() == Ash.Resource do
          {:ok, name}
        else
          {:error, "#{name} is not a loaded Ash resource"}
        end

      {:error, reason} ->
        {:error, "#{inspect(name)} is not a loaded module (#{inspect(reason)})"}
    end
  end

  defp resolve_resource(nil), do: {:error, "a resource name is required"}

  defp resolve_resource(other),
    do: {:error, "a resource name is required (got #{inspect(other)})"}

  defp field_name(field) when is_atom(field) and not is_nil(field), do: Atom.to_string(field)
  defp field_name(field) when is_binary(field), do: field

  # A field is an attribute, calculation, aggregate, or relationship of the
  # resource (relationship foreign keys included, so `mission_id` resolves).
  defp field_exists?(resource, name) when is_binary(name) do
    known =
      (Ash.Resource.Info.attributes(resource) ++
         Ash.Resource.Info.calculations(resource) ++
         Ash.Resource.Info.aggregates(resource) ++
         Ash.Resource.Info.relationships(resource))
      |> Enum.map(& &1.name)
      |> Enum.map(&Atom.to_string/1)

    name in known or
      name in Enum.map(Ash.Resource.Info.relationships(resource), fn relationship ->
        Atom.to_string(relationship.source_attribute)
      end)
  end

  ## -- the packet's sections ----------------------------------------------------

  defp load_run(nil), do: nil
  defp load_run(%Execution.Run{} = run), do: load_run(run.id)

  defp load_run(run_id) do
    try do
      case Ash.read_one(
             Ash.Query.filter(Ash.Query.new(Execution.Run), id == ^run_id),
             authorize?: false
           ) do
        {:ok, run} -> run
        _ -> nil
      end
    rescue
      _ -> nil
    end
  end

  defp run_section(nil), do: nil

  defp run_section(run) do
    keys = [
      :id,
      :run_key,
      :status,
      :origin,
      :mode,
      :agent_key,
      :subject_type,
      :subject_id,
      :step_count,
      :tool_call_count,
      :repair_count,
      :tainted?,
      :blocked_on,
      :budget_limit,
      :budget_spent,
      :budget_reserved,
      :deadline_at,
      :lease_expires_at,
      :cancel_requested_at,
      :inserted_at,
      :updated_at
    ]

    Map.new(Enum.map(keys, fn key -> {key, Map.get(run, key)} end))
  end

  # `instructions` is deliberately left out: it is sensitive, and the model
  # already received it in the prompt.
  defp agent_version_section(run) do
    case run do
      nil ->
        nil

      _ ->
        with {:ok, version} <-
               Ash.read_one(
                 Ash.Query.filter(
                   Ash.Query.new(Execution.AgentVersion),
                   id == ^run.agent_version_id
                 ),
                 authorize?: false
               ) do
          if is_nil(version) do
            nil
          else
            Map.new(
              Enum.map(
                [:key, :status, :model_profile, :toolset, :limits],
                fn key -> {key, Map.get(version, key)} end
              )
            )
          end
        else
          _ -> nil
        end
    end
  end

  # A run is about its mission when its subject names the mission resource
  # (the subject is the stable key; the fragment stores it as a string).
  defp mission_section(nil), do: nil

  defp mission_section(run) do
    with %{subject_type: subject_type, subject_id: subject_id} = run,
         true <- is_binary(subject_type) and is_binary(subject_id) and subject_id != "",
         true <- subject_type in ["Harness.Mission.Mission", "Mission.Mission"],
         {:ok, mission} <-
           Ash.read_one(
             Ash.Query.filter(
               Ash.Query.new(Mission.Mission),
               key == ^subject_id
             ),
             authorize?: false
           ) do
      if is_nil(mission) do
        nil
      else
        Map.new(
          Enum.map(
            [:key, :state, :created_at],
            fn key -> {key, Map.get(mission, key)} end
          )
        )
      end
    else
      _ -> nil
    end
  end

  # Workspace rows carry the P2 fields (`:path`, `:lease`) and pick up the
  # P3 ones (`:worktree_path`, `:base`, `:db_name`, `:status`) as they land:
  # every key the row actually has is copied, whichever set that is.
  defp workspace_section(nil), do: nil

  defp workspace_section(run) do
    with %{subject_type: subject_type, subject_id: subject_id} = run,
         true <- is_binary(subject_type) and is_binary(subject_id) and subject_id != "",
         true <- subject_type in ["Harness.Mission.Mission", "Mission.Mission"],
         {:ok, mission} <-
           Ash.read_one(
             Ash.Query.filter(
               Ash.Query.new(Mission.Mission),
               key == ^subject_id
             ),
             authorize?: false
           ),
         true <- not is_nil(mission),
         {:ok, workspace} <-
           Ash.read_one(
             Ash.Query.filter(
               Ash.Query.new(Mission.Workspace),
               mission_id == ^mission.id
             ),
             authorize?: false
           ) do
      if is_nil(workspace) do
        nil
      else
        known = [
          :id,
          :path,
          :worktree_path,
          :base,
          :db_name,
          :status,
          :lease,
          :mission_id,
          :created_at
        ]

        Map.new(Enum.map(known, fn key -> {key, Map.get(workspace, key)} end))
      end
    else
      _ -> nil
    end
  end

  defp steps_section(nil), do: nil

  defp steps_section(run) do
    try do
      case Ash.read(
             Execution.Step
             |> Ash.Query.new()
             |> Ash.Query.filter(run_id == ^run.id)
             |> Ash.Query.sort(desc: :seq)
             |> Ash.Query.limit(20)
             |> Ash.Query.select([:seq, :role]),
             authorize?: false
           ) do
        {:ok, steps} -> Enum.map(steps, fn step -> %{seq: step.seq, role: step.role} end)
        _ -> nil
      end
    rescue
      _ -> nil
    end
  end

  # `Harness.ToolCall` is slice 2's resource; until it lands (or when the
  # store has no table for it) the section degrades to `:not_loaded` /
  # `:unavailable` instead of failing the packet.
  defp tool_calls_section(nil), do: nil

  defp tool_calls_section(run) do
    case Code.ensure_loaded(Harness.ToolCall) do
      {:module, tool_call} ->
        keys =
          [:tool, :status, :started_at, :completed_at]
          |> Enum.filter(fn key ->
            tool_call
            |> Ash.Resource.Info.attributes()
            |> Enum.any?(&(&1.name == key))
          end)

        try do
          case Ash.read(
                 Ash.Query
                 |> Ash.Query.new(tool_call)
                 |> Ash.Query.filter(run_id == ^run.id)
                 |> Ash.Query.sort(desc: :started_at)
                 |> Ash.Query.limit(10)
                 |> Ash.Query.select(keys),
                 authorize?: false
               ) do
            {:ok, calls} ->
              Enum.map(calls, fn call ->
                Map.new(Enum.map(keys, fn key -> {key, Map.get(call, key)} end))
              end)

            _ ->
              nil
          end
        rescue
          _ -> :unavailable
        end

      _ ->
        :not_loaded
    end
  end

  ## -- probe sections -------------------------------------------------------

  defp memory_snapshot do
    :erlang.memory()
    |> Enum.into(%{})
    |> Map.take([:total, :processes, :binary, :code, :atom, :ets])
  end

  # One aggregate over the jobs table: counts by queue and state. This is
  # the "if cheap" probe — a single group-by over a raw connection
  # checkout, no per-row work, no query builder (raw SQL keeps this
  # section free of macros entirely). If the table is absent (an
  # unmigrated store) or the pool is down, the section degrades to a
  # marker instead of failing the packet.
  defp oban_snapshot do
    try do
      Harness.Repo.checkout(fn conn ->
        case Postgrex.query(
               conn,
               "SELECT queue, state, count(*)::int AS count FROM oban_jobs " <>
                 "GROUP BY queue, state",
               []
             ) do
          {:ok, result} -> result.rows
          {:error, error} -> {:error, error}
        end
      end)
      |> case do
        {:error, error} ->
          %{state: :unavailable, reason: Exception.message(error)}

        rows ->
          queues =
            Enum.reduce(rows, %{}, fn row, acc ->
              queue = row_get(row, "queue")
              state = row_get(row, "state")
              count = row_get(row, "count")

              Map.update(acc, queue, %{state => count}, &Map.put(&1, state, count))
            end)

          total = Enum.reduce(rows, 0, fn row, acc -> acc + (row_get(row, "count") || 0) end)

          %{state: :ok, queues: queues, total: total}
      end
    rescue
      error -> %{state: :unavailable, reason: Exception.message(error)}
    end
  end

  # Postgrex rows are keyword lists (string keys); tolerate a map too.
  defp row_get(row, key, default \\ nil) do
    case row do
      map when is_map(map) ->
        Map.get(map, key, default)

      list when is_list(list) ->
        Keyword.get(list, key, default)

      _ ->
        default
    end
  end

  # The daemon registry rows (slice 1's resource). `Map.get` over the whole
  # declared key set so the snapshot stays honest while the slice lands.
  defp daemons_snapshot do
    case Code.ensure_loaded(Harness.Mission.DaemonRegistry) do
      {:module, registry} ->
        read =
          Enum.find(Ash.Resource.Info.actions(registry), &(&1.type == :read))

        if read do
          query =
            Ash.Query.limit(Ash.Query.new(registry), 50)

          case Ash.read(query, action: read.name, authorize?: false) do
            {:ok, rows} ->
              Enum.map(rows, fn row ->
                idle = idle_seconds(Map.get(row, :last_seen))

                Map.new(
                  Enum.map(
                    [:worktree_path, :port, :pid, :status, :last_seen],
                    fn key -> {key, Map.get(row, key)} end
                  ) ++ [{:idle_seconds, idle}]
                )
              end)

            {:error, error} ->
              %{state: :unavailable, reason: Exception.message(error)}
          end
        else
          :no_read_action
        end

      _ ->
        :not_loaded
    end
  end

  defp idle_seconds(nil), do: nil

  defp idle_seconds(%DateTime{} = at) do
    max(0, DateTime.diff(DateTime.utc_now(), at))
  end

  defp idle_seconds(_), do: nil

  ## -- catalog helpers --------------------------------------------------------

  defp first_line(nil), do: nil

  defp first_line(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.at(0)
    |> String.trim()
  end

  # What a caller must supply: arguments that are not nullable and have no
  # default. Accepted attributes never count — the catalog is about the
  # action's declared inputs, not the record's fields.
  defp required_inputs(action) do
    action
    |> Map.get(:arguments, [])
    |> Enum.filter(fn argument ->
      argument.allow_nil? == false and is_nil(argument.default)
    end)
    |> Enum.map(&Atom.to_string(&1.name))
  end

  defp one_line_contract(action) do
    description = first_line(Map.get(action, :description))
    required = required_inputs(action)

    base = "##{action.name} (#{action.type})"

    description_part = if description, do: " — #{description}", else: ""

    required_part =
      if required == [], do: "", else: " [requires: #{Enum.join(required, ", ")}]"

    base <> description_part <> required_part
  end
end

defmodule Harness.Introspection.Actions do
  @moduledoc """
  The `run` implementations of the five introspection Run actions.

  Each one resolves the run the call belongs to, asks the pure surface
  (`Harness.Introspection`) for its payload, journals one `Harness.ToolCall`
  row (like the other P3 tools), and returns the payload JSON-encodes to.

  Resolving the run, in preference order:

  1. the action's `run_id` argument, when the caller supplied one;
  2. the loop's tool context (`context.ash_agent.run_id`);
  3. the invocation's lineage, when the call arrived through the
     governance plane (the executor passes `context.ash_agent.invocation_id`
     and the run's own rows carry the lineage).

  a call that resolves to no run still gets its payload where the surface
  allows one; the journal row is skipped rather than failing the surface.
  """

  alias Harness.Execution

  require Ash.Query

  def run_id(input, opts, context) do
    input.arguments.run_id ||
      ash_context(input, opts, context)[:run_id] ||
      invocation_run_id(ash_context(input, opts, context)[:invocation_id])
  end

  # The run the call belongs to, as a record or `nil`.
  def load_run(run_id) do
    case run_id do
      nil ->
        nil

      _ ->
        try do
          case Ash.read_one(
                 Ash.Query.filter(Ash.Query.new(Execution.Run), id == ^run_id),
                 authorize?: false
               ) do
            {:ok, run} -> run
            _ -> nil
          end
        rescue
          _ -> nil
        end
    end
  end

  # Journals the call; never fails the surface. The resource is slice 2's —
  # until it lands the journal is skipped (logged), and the surface answers
  # from the registry alone.
  # `status`/`started_at` are retained in the signature for callers; the
  # ToolCall resource (and the `:journalize` action) has no such fields, so
  # the underscored names are unused by design.
  def journal(run_id, tool, args, result, _status, _started_at) do
    cond do
      is_nil(run_id) ->
        :no_run

      not Code.ensure_loaded?(Harness.ToolCall) ->
        log_skip("journal skipped: Harness.ToolCall is not loaded yet")
        :skipped

      not create_action?(Harness.ToolCall) ->
        log_skip("journal skipped: Harness.ToolCall declares no create action")
        :skipped

      true ->
        # Only the attributes `:journalize` accepts: the resource has no
        # status/started_at/completed_at, and the pinned Ash defaults
        # `primary?` to false, so the action must be named explicitly.
        # Wrapped in rescue: this is a best-effort journal and must never
        # fail the surface.
        try do
          case Ash.create(
                 Harness.ToolCall,
                 %{
                   run_id: run_id,
                   tool: tool,
                   args: args,
                   result: result
                 },
                 action: :journalize,
                 actor: nil,
                 authorize?: false
               ) do
            {:ok, _call} ->
              :journaled

            {:error, error} ->
              log_skip("journal failed: #{Exception.message(error)}")
              :failed
          end
        rescue
          _ ->
            log_skip("journal raised; surface continues")
            :failed
        end
    end
  end

  defp create_action?(resource) do
    resource
    |> Ash.Resource.Info.actions()
    |> Enum.any?(&(&1.type == :create))
  end

  defp log_skip(message) do
    require Logger
    Logger.debug(message)
  end

  # The action's tool context under `:ash_agent`, from wherever Ash kept
  # it: the input's context map, the implementation context's source, or
  # the raw opts (the vendor's stepper and executor both put it there).
  defp ash_context(input, opts, context) do
    [input.context, Map.get(context, :source_context), Keyword.get(opts, :context)]
    |> Enum.reject(&is_nil/1)
    |> Enum.find_value(%{}, fn context ->
      Map.get(context, :ash_agent)
    end)
  end

  defp invocation_run_id(nil), do: nil

  defp invocation_run_id(invocation_id) do
    try do
      case Ash.read_one(
             Execution.Invocation
             |> Ash.Query.new()
             |> Ash.Query.filter(id == ^invocation_id)
             |> Ash.Query.select([:run_id]),
             authorize?: false
           ) do
        {:ok, %{run_id: run_id}} -> run_id
        _ -> nil
      end
    rescue
      _ -> nil
    end
  end

  defmodule DescribeResource do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    alias Harness.Introspection

    @impl true
    def run(input, opts, context) do
      started_at = DateTime.utc_now()
      run_id = Harness.Introspection.Actions.run_id(input, opts, context)
      run = Harness.Introspection.Actions.load_run(run_id)

      args = %{"resource" => input.arguments.resource, "action" => input.arguments.action}

      payload =
        Introspection.describe_resource(run, input.arguments.resource, input.arguments.action)

      result = Harness.Introspection.Actions.result_term(payload)

      Harness.Introspection.Actions.journal(
        run_id,
        "describe_resource",
        args,
        result,
        Harness.Introspection.Actions.status(payload),
        started_at
      )

      {:ok, Harness.Introspection.Actions.encode(payload)}
    end
  end

  defmodule ExplainPolicy do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    alias Harness.Introspection

    @impl true
    def run(input, opts, context) do
      started_at = DateTime.utc_now()
      run_id = Harness.Introspection.Actions.run_id(input, opts, context)
      run = Harness.Introspection.Actions.load_run(run_id)

      args = %{"resource" => input.arguments.resource, "field" => input.arguments.field}

      payload =
        Introspection.explain_policy(run, input.arguments.resource, input.arguments.field)

      result = Harness.Introspection.Actions.result_term(payload)

      Harness.Introspection.Actions.journal(
        run_id,
        "explain_policy",
        args,
        result,
        Harness.Introspection.Actions.status(payload),
        started_at
      )

      {:ok, Harness.Introspection.Actions.encode(payload)}
    end
  end

  defmodule ActionsCatalog do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    alias Harness.Introspection

    @impl true
    def run(input, opts, context) do
      started_at = DateTime.utc_now()
      run_id = Harness.Introspection.Actions.run_id(input, opts, context)
      run = Harness.Introspection.Actions.load_run(run_id)

      args = %{}
      payload = Introspection.actions_catalog(run)
      result = Harness.Introspection.Actions.result_term(payload)

      Harness.Introspection.Actions.journal(
        run_id,
        "actions_catalog",
        args,
        result,
        Harness.Introspection.Actions.status(payload),
        started_at
      )

      {:ok, Harness.Introspection.Actions.encode(payload)}
    end
  end

  defmodule RuntimeProbe do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    alias Harness.Introspection

    @impl true
    def run(input, opts, context) do
      started_at = DateTime.utc_now()
      run_id = Harness.Introspection.Actions.run_id(input, opts, context)
      run = Harness.Introspection.Actions.load_run(run_id)

      args = %{}
      payload = Introspection.runtime_probe(run)
      result = Harness.Introspection.Actions.result_term(payload)

      Harness.Introspection.Actions.journal(
        run_id,
        "runtime_probe",
        args,
        result,
        Harness.Introspection.Actions.status(payload),
        started_at
      )

      {:ok, Harness.Introspection.Actions.encode(payload)}
    end
  end

  defmodule ContextPacket do
    @moduledoc false
    use Ash.Resource.Actions.Implementation

    alias Harness.Introspection

    @impl true
    def run(input, opts, context) do
      started_at = DateTime.utc_now()
      run_id = Harness.Introspection.Actions.run_id(input, opts, context)
      run = Harness.Introspection.Actions.load_run(run_id)

      args = %{}
      payload = Introspection.context_packet(run)
      result = Harness.Introspection.Actions.result_term(payload)

      Harness.Introspection.Actions.journal(
        run_id,
        "context_packet",
        args,
        result,
        Harness.Introspection.Actions.status(payload),
        started_at
      )

      {:ok, Harness.Introspection.Actions.encode(payload)}
    end
  end

  # Public (not private): the action modules of this namespace call them.
  def status({:ok, _}), do: :ok
  def status({:error, _}), do: :error

  def result_term({:ok, term}), do: term
  def result_term({:error, message}), do: %{"error" => message}

  def encode(payload) do
    case Jason.encode(payload) do
      {:ok, text} -> text
      {:error, _} -> Jason.encode!(%{"error" => "the result is not JSON-encodable"})
    end
  end
end
