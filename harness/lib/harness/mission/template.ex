defmodule Harness.Mission.Template.CheckSlots do
  @moduledoc """
  Refuse a template whose `{{slot}}`s and declared params disagree, in either
  direction. A separate module because Spark resolves DSL change modules
  before the declaring module is compiled (self-reference fails).
  """

  use Ash.Resource.Change

  def slots(goal_text) do
    ~r/\{\{\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*\}\}/
    |> Regex.scan(goal_text || "")
    |> Enum.map(&List.last/1)
    |> Enum.uniq()
  end

  @impl true
  def change(changeset, _opts, _context) do
    goal = Ash.Changeset.get_attribute(changeset, :goal_text)
    params = Ash.Changeset.get_attribute(changeset, :params) || []

    found = slots(goal)
    missing = Enum.uniq(found) -- params
    extra = Enum.uniq(params -- found)

    cond do
      missing != [] ->
        Ash.Changeset.add_error(
          changeset,
          "the goal text names slots the template does not declare: #{Enum.join(missing, ", ")}"
        )

      extra != [] ->
        Ash.Changeset.add_error(
          changeset,
          "the template declares slots the goal text never uses: #{Enum.join(extra, ", ")}"
        )

      true ->
        changeset
    end
  end
end

defmodule Harness.Mission.Template do
  @moduledoc """
  A parameterised mission task (#180 stage 1), in table `mission_templates`.

  Goal text with `{{slot}}` placeholders, the task's test command and write
  scope, an optional envelope. `params` is the declaration of slots: the
  create action verifies that every `{{slot}}` in the goal text is declared
  and every declared slot appears, so a template that renders to nothing (a
  forgotten slot) is refused at declare time, not at instance time.

  An instance is a normal mission: `Harness.Mission.Templates.render/2`
  produces the task text a hand submission would carry, and the existing
  define-and-approve path digests the rendered item. Nothing about approval
  changes — a parameter change is a different digest, a different approval.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("mission_templates")
    repo(Harness.Repo)

    custom_indexes do
      index([:title], unique: true)
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:title, :string, allow_nil?: false, public?: true)
    attribute(:goal_text, :string, allow_nil?: false, public?: true)

    attribute(:test, :string, allow_nil?: true, public?: true)

    attribute(:scope, {:array, :string},
      default: [],
      allow_nil?: false,
      public?: true
    )

    attribute(:params, {:array, :string},
      default: [],
      allow_nil?: false,
      public?: true
    )

    # Plain map: the envelope's keys and bounds are validated at render time
    # against the task envelope's own keys, not with Ash constraints.
    attribute(:envelope, :map, default: %{}, allow_nil?: false, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:unique_title, [:title])
  end

  actions do
    defaults([:read, :destroy])

    update :default do
      primary?(true)
      accept([:goal_text, :test, :scope, :params, :envelope])
    end

    create :declare do
      description("Declare a template; slots must match params exactly")
      accept([:title, :goal_text, :test, :scope, :params, :envelope])

      change(Harness.Mission.Template.CheckSlots)
      upsert?(true)
      upsert_identity(:unique_title)
    end
  end

  @doc "The `{{slot}}` placeholders of a goal text, in order of appearance."
  @spec slots(String.t()) :: [String.t()]
  def slots(goal_text) do
    ~r/\{\{\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*\}\}/
    |> Regex.scan(goal_text || "")
    |> Enum.map(&List.last/1)
    |> Enum.uniq()
  end
end
