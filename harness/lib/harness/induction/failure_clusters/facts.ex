defmodule Harness.Induction.FailureClusters.Facts do
  @moduledoc """
  The closed fact vocabulary for the failure-cluster IR.

  Every fact comes from a recorded failure through the harness's own pure
  readers (`Harness.Tools.TestReport.parse/1`,
  `Harness.Bench.Suite.classify/1`) — nothing here guesses. A fact outside
  its declared domain is refused with an error, because a misread record
  would teach the learner nonsense.
  """

  @fields [:status, :failure_class, :suite, :compile_error, :tests_failed]
  @status ~w(completed failed timeout crashed refused env_blocked)
  @failure_classes [:transient, :indeterminate, :permanent, :timeout, :none]
  @clusters [
    :wrong_answer,
    :edit_rejected,
    :compile_fail,
    :test_fail,
    :check_fail,
    :timeout,
    :gave_up,
    :harness_plumbing,
    :env
  ]

  @type facts :: %{
          required(:status) => String.t(),
          required(:failure_class) => atom(),
          required(:suite) => :pass | :fail | :flake | :na,
          required(:compile_error) => boolean(),
          required(:tests_failed) => :none | :some
        }

  @doc "The fact fields a rule may condition on."
  def fields, do: @fields

  @doc "The bench's attribution vocabulary, in its declared order."
  def clusters, do: @clusters

  @doc "The values a field may take."
  @spec domain(atom()) :: [term()] | nil
  def domain(:status), do: @status
  def domain(:failure_class), do: @failure_classes
  def domain(:suite), do: [:pass, :fail, :flake, :na]
  def domain(:compile_error), do: [true, false]
  def domain(:tests_failed), do: [:none, :some]
  def domain(_other), do: nil

  @doc "Read a recorded failure into the fact vocabulary."
  @spec of(map()) :: facts()
  def of(record) when is_map(record) do
    status = Map.get(record, :status)

    unless status in @status do
      raise ArgumentError, "a recorded failure needs a known :status, got #{inspect(status)}"
    end

    failure_class =
      case Map.get(record, :failure_class) do
        nil -> :none
        class when class in @failure_classes -> class
        other -> raise ArgumentError, "unknown :failure_class #{inspect(other)}"
      end

    case Map.get(record, :suite_output) do
      nil ->
        %{
          status: status,
          failure_class: failure_class,
          suite: :na,
          compile_error: false,
          tests_failed: :none
        }

      output ->
        report = Harness.Tools.TestReport.parse(output)
        compile_error = Map.get(report, :compile_error) != nil

        tests_failed =
          if is_integer(Map.get(report, :failed)) and Map.get(report, :failed) > 0,
            do: :some,
            else: :none

        suite =
          cond do
            compile_error -> :na
            match?({:flake, _}, Harness.Bench.Suite.classify(output)) -> :flake
            match?({:fail, []}, Harness.Bench.Suite.classify(output)) -> :pass
            true -> :fail
          end

        %{
          status: status,
          failure_class: failure_class,
          suite: suite,
          compile_error: compile_error,
          tests_failed: tests_failed
        }
    end
  end

  @doc """
  The candidate budget: at most `ctx.max_rules` rules, at most two
  conditions per rule, a catch-all only on the last rule, no two rules with
  the same conditions, every field and value and cluster inside its
  declared vocabulary.
  """
  @spec valid_candidate?(map(), map()) :: boolean()
  def valid_candidate?(candidate, ctx) when is_map(candidate) and is_map(ctx) do
    rules = Map.get(candidate, :rules)

    is_list(rules) and length(rules) <= ctx.max_rules and Enum.all?(rules, &rule_valid?(&1, ctx)) and
      budget?(rules)
  end

  def valid_candidate?(_candidate, _ctx), do: false

  @doc "The first rule whose conditions all match decides; otherwise nothing."
  @spec assign([map()], facts()) :: atom()
  def assign([], _facts), do: :unclustered

  def assign([rule | rest], facts) do
    if Enum.all?(rule.when, fn {field, value} -> Map.fetch!(facts, field) == value end) do
      rule.cluster
    else
      assign(rest, facts)
    end
  end

  defp rule_valid?(rule, ctx) when is_map(rule) do
    when_list = Map.get(rule, :when)
    cluster = Map.get(rule, :cluster)

    is_list(when_list) and length(when_list) <= 2 and cluster in ctx.clusters and
      Enum.all?(when_list, fn {field, value} ->
        field in fields() and value in (domain(field) || [])
      end)
  end

  defp rule_valid?(_rule, _ctx), do: false

  defp budget?(rules) do
    conditions = Enum.map(rules, &Enum.sort(Map.get(&1, :when)))
    unique? = conditions == Enum.uniq(conditions)

    # a catch-all may sit only on the last rule
    catch_all_last? =
      rules |> Enum.drop(-1) |> Enum.all?(&(Map.get(&1, :when, [:sentinel]) != []))

    unique? and catch_all_last?
  end
end
