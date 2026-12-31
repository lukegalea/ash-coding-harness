defmodule Harness.RepoFile do
  @moduledoc """
  A file of the repository under harness, as seen by the agent.

  Seeded from the working tree (priv/repo/seeds.exs) and read back through
  the `read_file` action, which the toolset exposes to in-loop runs as a
  pure read (`open_world? false`: the content is app data, not the
  filesystem).
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  postgres do
    table("repo_files")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :name, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      constraints(max_length: 512)
    end

    attribute :path, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      constraints(max_length: 1024)
    end

    attribute :content, Harness.Type.HarnessTerm do
      public?(true)
      writable?(true)
      allow_nil?(false)
      sensitive?(true)
    end
  end

  identities do
    identity(:unique_path, [:path])
  end

  actions do
    defaults([:read])

    create :seed do
      description("Insert or replace a seeded file by path.")
      # Ash >= 3.0 defaults to NO attributes accepted (the `accept` option
      # docs say so explicitly; pre-3 accepted all public writable). Without
      # an explicit accept list every param key is rejected NoSuchInput and
      # the cache_action_inputs transformer persists an empty input set —
      # the 2026-11-14 seeds failure.
      accept([:name, :path, :content])
    end

    read :list_files do
      description("Files whose path starts with the given prefix (empty for all).")

      argument :prefix, :string do
        allow_nil?(false)
        default("")
      end

      filter(expr(like(path, ^arg(:prefix) <> "%")))
    end

    read :read_file do
      description("Read one file by path.")

      argument :path, :string do
        allow_nil?(false)
      end

      filter(expr(path == ^arg(:path)))
    end
  end

  effects do
    action(:list_files, kind: :read, read_only?: true, open_world?: false, needs: [:fs])
    action(:read_file, kind: :read, read_only?: true, open_world?: false, needs: [:fs])
  end

  policies do
    policy action_type([:create, :read]) do
      description("owners read the repository")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
