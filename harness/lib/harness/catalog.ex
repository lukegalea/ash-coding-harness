defmodule Harness.Catalog do
  @moduledoc """
  The project catalog: what the harness works on.
  """
  defmodule Project do
    @moduledoc """
    A repository the harness works on: its path, its VCS and the files
    the agent may read. Seeded at boot; registered for P9 self-hosting.
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer]

    postgres do
      table("projects")
      repo(Harness.Repo)
    end

    attributes do
      uuid_primary_key(:id)

      attribute :path, :string do
        public?(true)
        writable?(true)
        allow_nil?(false)
        constraints(max_length: 1024)
      end

      attribute :vcs, :string do
        public?(true)
        writable?(true)
        allow_nil?(false)
        default("git")
        constraints(max_length: 64)
      end

      attribute :registered_at, :utc_datetime do
        public?(true)
        writable?(false)
        default(&DateTime.utc_now/0)
      end
    end

    identities do
      identity(:unique_path, [:path])
    end

    actions do
      defaults([:read])

      create :register do
        description("Register a repository.")
        # Explicit accept: Ash >= 3.0 accepts no attributes by default.
        accept([:path, :vcs])
      end
    end

    policies do
      policy do
        description("owners manage the catalog")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end
end
