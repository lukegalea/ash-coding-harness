import Config

config :fixture,
  ecto_repos: [Fixture.Repo],
  ash_domains: [Fixture.Security, Fixture.Landing, Fixture.Library],
  # The domains whose types hold landed source rows. The asker is granted a read on
  # every other type of the question domains and on none of these.
  landing_domains: [Fixture.Landing],
  # The domains whose types a question may be about: everything but the grant model.
  question_domains: [Fixture.Landing, Fixture.Library]

# Codepoints is how SQL counts length, so validation agrees with the data layer.
config :ash, default_string_length_count: :codepoints

config :ash_platform, actor_context: Fixture.Security.ActorContext

config :logger, level: :info

import_config "#{config_env()}.exs"
