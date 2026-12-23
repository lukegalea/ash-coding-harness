import Config

config :fixture,
  ecto_repos: [Fixture.Repo],
  ash_domains: [Fixture.Security, Fixture.Landing, Fixture.Library, AshAsker.Execution],
  # The domains whose types hold landed source rows. The asker is granted a read on
  # every other type of the question domains and on none of these.
  landing_domains: [Fixture.Landing],
  # The domains whose types a question may be about: everything but the grant model.
  question_domains: [Fixture.Landing, Fixture.Library]

# How the asker's records cite a landed row: an `AshProvenance.Address` under
# https://<authority>/<slice_id>, its type the one named here for the row's stream and its
# id the row's own key (`AshAsker.Address`). Streams are the source's words, not types
# of the model.
config :ash_asker, :address,
  authority: "toollib.example",
  types: %{"tools" => "tool", "loans" => "loan"}

# Codepoints is how SQL counts length, so validation agrees with the data layer.
config :ash, default_string_length_count: :codepoints

config :ash_platform, actor_context: Fixture.Security.ActorContext

# The asker's model (`mix fixture.ask`). The key is read from the variable named here when
# a call is made, never stored; the price is what the task's cost estimate and cap use,
# in US dollars per million tokens. Nothing here reaches the harness's own config.
runtime = [
  provider: :openrouter,
  model: "deepseek/deepseek-v4.1-flash-1214",
  api_key_env: "OPENROUTER_API_KEY",
  price: %{input: 0.15, output: 0.60}
]

# The asker package reaches the model, prices a run and guards it from these values.
config :ash_asker, :runtime, runtime

# The fixture is the asker's first host (`Fixture.AskerHost`); the run machinery's tables live
# in its repo.
config :ash_asker, host: Fixture.AskerHost, repo: Fixture.Repo

config :logger, level: :info

import_config "#{config_env()}.exs"
