[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test,priv}/**/*.{ex,exs}"],
  import_deps: [:oban],
  # stream_data's `check all ... do` / `property "..." do` (test/properties); the dep is test-only, so its
  # own exported list cannot be imported in every environment.
  locals_without_parens: [all: :*, check: 1, check: 2, property: 1, property: 2, property: 3]
]
