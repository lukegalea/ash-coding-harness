import Config

# The account service runs in prod. Debug logging includes every Ash query and
# its parameters, which can hold run inputs and grows the journal without limit.
config :logger, level: :info
