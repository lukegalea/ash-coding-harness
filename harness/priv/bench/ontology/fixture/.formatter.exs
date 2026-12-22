# The same style as the harness (parens on DSL calls), so the harness's own
# `mix format --check-formatted`, whose inputs include priv/**, agrees with this one.
[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}", "priv/repo/**/*.exs"]
]
