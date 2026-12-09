defmodule Harness.Mission.Policy do
  @moduledoc """
  Owner-delegation governance v1 (programme P6, item 2): the versioned
  approval policy a mission runs under.

  A policy routes each governed effect to one of three lanes:

  * `:routine` — auto-approved: workspace-scoped reads/searches/edits and
    the journal. Never leaves the workspace.
  * `:sensitive` — approved *in mission* if a judgment gate passes and the
    per-step cap holds (P5 gates the actual check): tests, migrations,
    daemon restarts, worktree create/teardown.
  * `:reserved` — never auto-approved: push, deploy, OpenAI-compatible changes, writes
    to programme-protected paths. These always route to the person gate
    (owner involvement point per the programme).

  Versioning: a mission start requires a policy *version* present in the
  mission lock (`Harness.Mission.Lock`); the approval authority consulted
  per effect is built from the locked policy, not from config. The P2
  `:small_team` authority stub is replaced by this once the mission runner
  wires it (P6.1).
  """

  defstruct [
    :version,
    :approved_by,
    posture: :auto_approve,
    lanes: %{},
    budgets: %{repairs: 3, wall_ms: 21_600_000, tokens: 4_000_000},
    failure: %{on_repair_exhausted: :checkpoint_and_stop, on_person_gate: :park_and_notify},
    protected_paths: []
  ]

  @failure %{on_repair_exhausted: :checkpoint_and_stop, on_person_gate: :park_and_notify}

  @lanes [:routine, :sensitive, :reserved]

  @doc """
  Parse a `policy.exs` file (an Elixir script evaluating to a keyword
  list / map) into a `%Policy{}`, validating lanes, posture, budgets.
  """
  def from_file(path) do
    result =
      try do
        Code.eval_file(path)
      rescue
        err -> {:error, Exception.message(err)}
      end

    case result do
      {:error, reason} ->
        {:error, "policy file failed to evaluate: #{reason}"}

      {term, _binding} when is_map(term) or is_list(term) ->
        from_term(term)

      {other, _binding} ->
        {:error, "policy file did not evaluate to a map or keyword list (#{inspect(other)})"}
    end
  end

  def from_term(term) when is_map(term) do
    from_term(Map.to_list(term))
  end

  def from_term(list) when is_list(list) do
    kw = Map.new(list)
    lanes = validate_lanes(kw[:lanes] || %{})
    posture = kw[:posture] || :auto_approve
    budgets = validate_budgets(kw[:budgets] || %{})

    base = %__MODULE__{
      version: kw[:version],
      approved_by: kw[:approved_by],
      posture: posture,
      lanes: lanes,
      budgets: budgets,
      failure: kw[:failure] || @failure,
      protected_paths: kw[:protected_paths] || []
    }

    if base.version in [nil, ""], do: {:error, "policy requires a version"}, else: {:ok, base}
  end

  def failure, do: @failure

  @doc """
  Route an effect to its lane and disposition.

  `effect_ref` is the tool/operation name (an atom, e.g. `:ash_edit`,
  `:create_worktree`). Returns:

  * `{:ok, :approved, lane}` — auto-approved on the lane;
  * `{:ok, :gate, lane}` — approved only if the P5 judgment gate passes;
  * `{:person_gate, lane, reason}` — owner involvement required.

  An effect with no lane mapping is `:reserved` (fail closed).
  """
  def authorize(policy, effect_ref) do
    effect = normalize(effect_ref)

    case Map.get(policy.lanes, :routine) do
      %{allow: allow} ->
        if effect in allow, do: {:ok, :approved, :routine}, else: check_sensitive(policy, effect)

      _ ->
        check_sensitive(policy, effect)
    end
  end

  defp check_sensitive(policy, effect) do
    sensitive = Map.get(policy.lanes, :sensitive)

    if sensitive != nil and effect in Map.get(sensitive, :allow, []) do
      {:ok, :gate, :sensitive}
    else
      {:person_gate, :reserved, "#{inspect(effect)} not in routine/sensitive lanes"}
    end
  end

  defp validate_lanes(lanes) when is_map(lanes) do
    for lane <- @lanes, into: %{} do
      map = lanes[lane] || %{}
      {lane, %{allow: map[:allow] || [], max_per_step: map[:max_per_step] || 100}}
    end
  end

  defp validate_budgets(budgets) when is_map(budgets) do
    %{
      repairs: kw(budgets, :repairs, 3),
      wall_ms: kw(budgets, :wall_ms, 21_600_000),
      tokens: kw(budgets, :tokens, 4_000_000)
    }
  end

  defp kw(map, key, default) do
    value = Map.get(map, key, default)
    if is_integer(value) and value > 0, do: value, else: default
  end

  defp normalize(ref) when is_atom(ref), do: ref
  defp normalize(ref) when is_binary(ref), do: String.to_atom(ref)
end
