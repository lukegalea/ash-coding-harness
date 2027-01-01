import Config

# The model registry: HARNESS_MODEL_KEY=<key> names an entry in
# config/models.exs, and its settings replace the variables below. A cloud
# entry (or HARNESS_LLM_PROVIDER=openrouter) is refused unless the run's
# environment sets HARNESS_CLOUD_APPROVED=<provider>. With no key, the older
# variables apply unchanged. `from_env!` is pure (lib/harness/model/select.ex).
{registry_entries, _} = Code.eval_file(Path.join(__DIR__, "models.exs"))

# The test suite is hermetic with respect to the registry: `mix test` ignores these variables,
# so the same suite is green whichever model an arm runs on. Before this, a cloud arm
# (HARNESS_MODEL_KEY set) ran a suite that failed `telemetry_test.exs`, and the bench's
# evaluator and the mission done-check both ran that suite.
selection_env =
  if config_env() == :test do
    Map.drop(
      System.get_env(),
      ~w(HARNESS_MODEL_KEY HARNESS_CLOUD_APPROVED HARNESS_PROVIDER_ORDER HARNESS_LLM_PROVIDER)
    )
  else
    System.get_env()
  end

model_selection =
  cond do
    Code.ensure_loaded?(Harness.Model.Select) ->
      Harness.Model.Select.from_env!(selection_env, registry_entries)

    selection_env["HARNESS_MODEL_KEY"] not in [nil, ""] or
        selection_env["HARNESS_LLM_PROVIDER"] == "openrouter" ->
      raise "HARNESS_MODEL_KEY or a cloud provider is set, but Harness.Model.Select is not loaded " <>
              "(compile first); refusing to fall back to the local model"

    true ->
      nil
  end

# Local inference: an OpenAI-compatible serve, auth-none (a dummy key
# satisfies req_llm). All of it is environment-overridable; the defaults
# are local endpoints.
local_url =
  (model_selection && model_selection.base_url) ||
    System.get_env("HARNESS_LOCAL_URL", Map.fetch!(registry_entries, "default").base_url_default)

# The older variable path goes through the same gate as a registry key.
local_url =
  if Code.ensure_loaded?(Harness.Model.Select),
    do: Harness.Model.Select.local_url!(local_url, "HARNESS_LOCAL_URL"),
    else: local_url

# The agent's req_llm model id — deliberately NOT HARNESS_MODEL: that
# variable is the bench's record label, not a model id. Reading it here
# sent the label to the serve as the model id, and every model call
# 404'd model_not_found.
local_model =
  (model_selection && model_selection.model_id) ||
    System.get_env("HARNESS_AGENT_MODEL", "local-coder/qwen3.8-27b")

# The served model name of a local serve: an OpenAI-compatible serve answers to
# the name it advertises (GET /v1/models). The registry's `model` and `llm_db`
# stay the harness's identity for the local model (the overlay, the declared
# revision, the price and context lookups), and HARNESS_LOCAL_MODEL only says
# what the serve calls it when the two differ. A cloud selection is never
# overridden.
local_model =
  case {model_selection && model_selection.cloud?, System.get_env("HARNESS_LOCAL_MODEL")} do
    {false, name} when is_binary(name) and name != "" -> name
    _ -> local_model
  end

local_api_key =
  (model_selection && not model_selection.cloud? && model_selection.api_key) ||
    System.get_env("HARNESS_API_KEY", "local")

# The agent's backend. The default is the local serve;
# `HARNESS_LLM_PROVIDER=openrouter` switches to the req_llm `:openrouter`
# provider (default base https://openrouter.ai/api/v1; the key comes from
# HARNESS_API_KEY, then OPENROUTER_API_KEY — the real key arrives via the
# fire's environment, never in a commit or a pasted log line). When the model
# id is routed through OpenRouter, HARNESS_PROVIDER_ORDER pins the serving
# provider: a comma list becomes the `provider.order` body field with
# allow_fallbacks false, so OpenRouter tries exactly those, in order, and
# never rolls the rest of the pool.
llm_provider =
  (model_selection && model_selection.llm_provider) ||
    Map.get(selection_env, "HARNESS_LLM_PROVIDER", "openai")

# The per-call output cap (`max_tokens`). 32,768 unless HARNESS_MAX_TOKENS names another (a reply that stops at
# the cap is asked again by `Harness.AI.GuardedReqLLM`). The test suite ignores the variable (hermetic).
max_tokens =
  case if(config_env() != :test, do: System.get_env("HARNESS_MAX_TOKENS")) do
    nil -> 32_768
    "" -> 32_768
    value -> String.to_integer(value)
  end

stream_opts = [
  # Bounded output (the plan's cap) and an idle timeout that survives a
  # cold model load (some serves unload after idle;
  # the first call of an hour can take minutes before the first token).
  # 900s (2026-11-16): 300s aborted a live P3 run mid-reasoning — the
  # a 27B thinks for minutes at a time under load, and a 5-minute
  # token gap is normal there. The run's own deadline is the outer bound;
  # this only kills streams that truly stop making semantic progress.
  max_tokens: max_tokens,
  stream_idle_timeout: 900_000,
  connect_timeout: 30_000
]

# The stall limit (`Harness.AI.GuardedReqLLM`): a model call that stalls is
# abandoned and asked again, within the same step, before the last attempt runs
# on the call's remaining budget. What the limit measures, and how long it is,
# depends on the model (`Harness.Model.Stall`):
#
#   * cloud (OpenRouter): a limit on the WHOLE attempt, up to 3 attempts. Its
#     length is the registry entry's `stall_limit_ms`, derived per model from the
#     journal (`scripts/stall-limit.sh`, rule in config/models.exs); a model with
#     no journal keeps 60 s. DeepSeek's calls were 0.38% over 60 s on a healthy
#     day; qwen38-27b's heavy tail cut 1.74% of first attempts at 60 s.
#   * the local 27B: 8 minutes of INACTIVITY (no content, thinking or tool-call
#     chunk), up to 2 attempts. It thinks for minutes at a time (the longest call
#     of one draw took 955 s), so a total limit would cut healthy calls; silence
#     is the signal. The longest healthy silence is its prefill: 17k uncached
#     tokens took ~45 s, a cold 100k-token prompt would take ~265 s.
#
# HARNESS_STREAM_STALL_MS overrides the limit's length ("0" turns it off). Not
# read, and no model default applied, under MIX_ENV=test (the tests set their own).
local_model? = llm_provider != "openrouter"

stall_env = if config_env() != :test, do: System.get_env(), else: %{}

if config_env() != :test and not Code.ensure_loaded?(Harness.Model.Stall),
  do:
    raise(
      "Harness.Model.Stall is not loaded (compile first): the stall limit and step lease come from it"
    )

stall =
  if config_env() == :test,
    do: %{stall_ms: nil, stall: if(local_model?, do: :idle, else: :total), attempts: 1},
    else: Harness.Model.Stall.policy(model_selection, local_model?, registry_entries, stall_env)

config :harness, Harness.AI.GuardedReqLLM,
  stall_ms: stall.stall_ms,
  stall: stall.stall,
  attempts: stall.attempts

# The step lease (`Harness.Execution.StepLease`): how long a claimed step may run
# before the vendor's recover sweep claims it again, whether or not its model
# call is still decoding. The vendor's 300 s is right for a fast cloud model and
# wrong for the local 27B, whose turns run to ~16 minutes: in one draw, 8 steps
# were asked again at 300 s while the first call was still streaming (12 extra
# calls, 4,659 s of duplicated decode). Local: 30 minutes, which covers the
# longest call that can finish (32,768 output tokens at the 27 tok/s the slowest
# turn decoded at is 20 minutes). Cloud: room for every stall attempt,
# `(attempts + 1) * limit + 30 s`, never under 300 s. The cost of a long lease is
# that a worker that dies mid-call (a BEAM restart) leaves its run unrecovered for
# the whole lease. HARNESS_STEP_LEASE_MS overrides it.
step_lease_ms =
  if config_env() == :test,
    do: 300_000,
    else: Harness.Model.Stall.step_lease_ms(stall, local_model?, stall_env)

config :harness, Harness.Execution.StepLease, ms: step_lease_ms

# An inline model spec (a map bypasses the LLMDB catalog, which does not
# know the local serve; the OpenRouter model id needs no catalog entry
# either — the provider is named in the spec). Gotcha found while making
# P2.2 pass: LLMDB.Model normalizes the spec's base_url and strips the `/v1`
# segment, and req_llm only reads base_url from the spec when it is absent
# from the request opts — so base_url must be set in req_llm_opts (where it
# is taken verbatim) or requests 404 on `…/chat/completions`. api_key
# likewise must come from the opts, not the spec; the auth-none serve
# accepts any dummy key, and OpenRouter takes the real one.
{agent_model, agent_req_llm_opts} =
  if llm_provider == "openrouter" do
    api_key =
      (model_selection && model_selection.api_key) || System.get_env("HARNESS_API_KEY") ||
        System.get_env("OPENROUTER_API_KEY") || "local"

    # The provider pin: the req_llm openrouter provider passes the
    # openrouter_provider map through verbatim into the `provider` body
    # field (deps/req_llm/.../providers/openrouter.ex: no key filtering),
    # so OpenRouter's own fields apply (guide: guides/openrouter.md).
    provider_order =
      cond do
        model_selection -> model_selection.provider_order
        names = selection_env["HARNESS_PROVIDER_ORDER"] -> String.split(names, ",", trim: true)
        true -> nil
      end

    pin =
      case provider_order do
        order when order in [nil, []] ->
          []

        order ->
          [provider_options: [openrouter_provider: %{order: order, allow_fallbacks: false}]]
      end

    {%{id: local_model, provider: :openrouter}, [api_key: api_key] ++ stream_opts ++ pin}
  else
    {%{id: local_model, provider: :openai},
     [base_url: local_url, api_key: local_api_key] ++ stream_opts}
  end

# The local model's identity. `revision` is the weights'
# source and revision as declared by whoever deployed the model (a claim);
# the fingerprint (canary prompts at temperature 0) is the behavioural check.
# Only the OpenAI-compatible local endpoint is fingerprinted, and only when
# it is the agent's provider.
config :harness, :local_model,
  models: %{
    local_model => %{
      base_url: local_url,
      revision: System.get_env("HARNESS_LOCAL_REVISION", "undeclared")
    }
  }

if config_env() != :test do
  config :harness, Harness.Model.Fingerprint,
    enabled: llm_provider != "openrouter" and System.get_env("HARNESS_FINGERPRINT", "1") != "0",
    models: [%{id: local_model, base_url: local_url, api_key: local_api_key}]
end

config :harness, Harness.AgentRuntime,
  model: agent_model,
  req_llm_opts: agent_req_llm_opts

# The registry key this run was started under (nil without HARNESS_MODEL_KEY):
# telemetry adds cost and, for a cloud model, who served each call.
config :harness, Harness.Model.Registry,
  entries: registry_entries,
  active: model_selection && model_selection.key

# The HMAC key invocation argument digests are taken under. Derive one for
# any real deployment; a fixed dev key keeps local runs reproducible.
digest_key =
  System.get_env("HARNESS_DIGEST_KEY", "harness-dev-digest-key")

config :harness, Harness.Execution.DigestKey, key: digest_key

# The daemon pool (P3): registry port range, idle TTL (the acceptance
# scripts shorten it via HARNESS_DAEMON_IDLE_TTL_SECONDS at run time — the
# pool re-reads the env at each sweep, so the config value is the default),
# and the heartbeat interval.
daemon_ttl =
  case Integer.parse(System.get_env("HARNESS_DAEMON_IDLE_TTL_SECONDS") || "1800") do
    {n, _} when n > 0 ->
      n

    _ ->
      1800
  end

daemon_boot =
  case Integer.parse(System.get_env("HARNESS_DAEMON_BOOT_TIMEOUT_MS") || "300000") do
    {n, _} when n > 0 ->
      n

    _ ->
      300_000
  end

daemon_range =
  if Code.ensure_loaded?(Harness.Execution.DaemonPortRange) do
    Harness.Execution.DaemonPortRange.parse!(System.get_env("HARNESS_DAEMON_PORT_RANGE"))
  else
    {4100, 4119}
  end

config :harness, :daemon_pool,
  port_range: daemon_range,
  idle_ttl_seconds: daemon_ttl,
  heartbeat_seconds: 30,
  boot_timeout_ms: daemon_boot

# Memory v1: the extractor's small chat model (OpenAI-compatible,
# auth-none) and the pluggable rerank stage, which
# ships DISABLED (no reranker is deployed anywhere yet; the OpenAI-compatible doc plans it
# as a later addition on the same host/port pattern).
chat_url = System.get_env("HARNESS_CHAT_URL", "http://localhost:8080/v1")
chat_model = System.get_env("HARNESS_CHAT_MODEL", "local_chat-9b")
rerank_url = System.get_env("HARNESS_RERANK_URL", "http://127.0.0.1:8082/v1")
rerank_model = System.get_env("HARNESS_RERANK_MODEL", "Qwen/Qwen3-Reranker-0.6B")

config :harness, :memory,
  local_chat_url: chat_url,
  local_chat_model: chat_model,
  rerank: [
    enabled: System.get_env("HARNESS_RERANK_ENABLED", "false") == "true",
    url: rerank_url,
    model: rerank_model
  ]

# The done-condition's judge (Harness.Mission.Judge): off unless
# HARNESS_MISSION_JUDGE=1, so a judged criterion waits on a person. On, it is
# the local serves only: local embeddings for recall, a deterministic
# lexical rerank (no reranker is deployed), and the local coder model through an
# ash_judgments profile for the decide and verdict stages. Never a cloud model.
if System.get_env("HARNESS_MISSION_JUDGE") == "1" do
  config :ash_judgments,
    region: :ca,
    profiles: [
      [
        name: :harness_judge,
        model: System.get_env("HARNESS_JUDGE_MODEL", local_model),
        # References, resolved at call time (the package refuses literals).
        base_url: {:system, "HARNESS_JUDGE_URL", local_url},
        api_key: {:system, "HARNESS_API_KEY", "local"},
        residency: :in_cluster,
        region: :ca
      ]
    ]

  config :harness, Harness.Mission.Judge,
    judge: [
      embedder:
        {Harness.Mission.Judge.Embeddings,
         base_url: System.get_env("HARNESS_EMBED_URL", "http://localhost:8081/v1"),
         model: System.get_env("HARNESS_EMBED_MODEL", "Qwen3-Embedding-0.6B")},
      reranker: {Harness.Mission.Judge.LexicalReranker, []},
      decider: {AshJudgments.Acceptance, profile: :harness_judge},
      verdicter: {AshJudgments.Acceptance, profile: :harness_judge},
      ledger: {Harness.Mission.Judge.SpanLedger, []}
    ]
end

# The repository datasource. The devenv postgres is trust-auth on the
# local socket pair; the role is the conventional `postgres` (devenv.nix
# initialScript), the port comes from the devenv environment.
# PGHOST is deliberately NOT read: the devenv postgres module may export the
# unix-socket *directory*, which is not a valid TCP host in a url:// URL. The
# cluster listens on 127.0.0.1 (devenv.nix listen_addresses); the port IS read
# back from the environment (devenv.nix enterShell) because devenv may shift
# it to dodge collisions.
db_user = System.get_env("DB_USER", "postgres")
db_host = System.get_env("HARNESS_DB_HOST", "127.0.0.1")
db_port = System.get_env("PGPORT", "5432")
# The database name must track the MIX_ENV: the devenv shell exports
# PGDATABASE=<its dev database> for *every* env, so reading it unconditionally
# redirects MIX_ENV=test (and `mix ecto.migrate` under it) at the dev DB —
# the 2026-11-17 P4 gate failure: memory tests queried the dev DB and got
# `no_run` for their fixtures while the test DB sat unmigrated. Test uses the
# PGDATABASE_TEST override (matching config/test.exs); the dev/prod shells use
# the devenv-exported PGDATABASE.
db_name =
  if config_env() == :test do
    System.get_env("PGDATABASE_TEST", "harness_test")
  else
    System.get_env("PGDATABASE", "harness_#{config_env()}")
  end

# AshPostgres.Repo is a thin wrapper over Ecto.Repo: the datasource is the
# normal Ecto.Repo config (url, pool).
# A unix-socket-only deployment sets HARNESS_DB_SOCKET_DIR (and PGPORT, the
# socket file's port) and never listens on TCP; migrations may pass DB_PASSWORD
# from their own credential file, while the service keeps no password.
db_socket_dir = System.get_env("HARNESS_DB_SOCKET_DIR")

db_repo_opts =
  if is_binary(db_socket_dir) and db_socket_dir != "" do
    port =
      case Integer.parse(db_port) do
        {n, _} when n > 0 -> n
        _ -> 5432
      end

    opts = [username: db_user, database: db_name, socket_dir: db_socket_dir, port: port]

    case System.get_env("DB_PASSWORD") do
      password when is_binary(password) and password != "" ->
        Keyword.put(opts, :password, password)

      _ ->
        opts
    end
  else
    [url: "postgres://#{db_user}@#{db_host}:#{db_port}/#{db_name}"]
  end

config :harness, Harness.Repo, [pool_size: 10, pool_timeout: 15_000] ++ db_repo_opts

# The provenance explainer's subject-address base
# (`Harness.Mission.Explainer`). The package accepts only an absolute
# http(s) URI (no trailing slash, query or fragment), so the default is a
# synthetic local name, not a URN.
config :harness,
       :provenance_base,
       System.get_env("HARNESS_PROVENANCE_BASE", "http://harness.local")

# The owner's id and label (`Harness.Execution.Identity`). Unset, they stay what the compile-time
# configuration says: a host names the owner there, in its own id's kind, and nothing here
# overrides it.
if owner_id = System.get_env("HARNESS_OWNER_ID") do
  config :harness, :owner_id, owner_id
end

if owner_label = System.get_env("HARNESS_OWNER_LABEL") do
  config :harness, :owner_label, owner_label
end

# The reasoning cap (`Harness.AI.ReasoningCap`): how many tokens a model may reason
# in one call before the harness stops the stream and asks the call again with thinking off.
# Per agent version. Default none (unchanged behaviour). HARNESS_REASONING_CAP=1200 caps every
# agent version; "coder-bench-wall:1200,coder:900" names versions. A malformed value is an error
# when a run starts, not a silent no-cap. Test ignores the variable (hermetic suite).
config :harness,
       :reasoning_cap,
       if(config_env() != :test, do: System.get_env("HARNESS_REASONING_CAP"))

# Reasoning switched off for every call (`Harness.AI.ReasoningCap.thinking_for_version/1`):
# HARNESS_REASONING=off (every agent version) or "coder-bench-wall:off". On OpenRouter this sends
# `reasoning: {enabled: false}`; on an OpenAI-compatible server `chat_template_kwargs:
# {enable_thinking: false}`. Default unset: the model reasons as before. Test ignores the variable.
config :harness,
       :reasoning,
       if(config_env() != :test, do: System.get_env("HARNESS_REASONING"))

# The economy section's variant (`Harness.Loop.Economy`): unset is economy-1 (unchanged);
# HARNESS_ECONOMY=2 drops its "Verify once, narrowly" and "Stop when the task is done" lines. Read when
# the agent versions are seeded (the prompt is stored in the version). Test ignores the variable.
config :harness,
       :economy,
       if(config_env() != :test, do: System.get_env("HARNESS_ECONOMY"))

# The dynamic structured-edit steering note (`Harness.Loop.EditPolicy`,
# appended by `Harness.AgentRuntime.prepare_messages/2`). Default OFF: a
# three-arm fire (draw 2) found the nudge arm better than baseline on every
# axis, and its confirmation fire (draw 3, 22 fresh runs) did not reproduce
# that win — nudge-noise. Opt in with HARNESS_EDIT_POLICY=1.
# Test ignores the variable: the suite stays hermetic, and tests that exercise
# the wiring set the config explicitly.
config :harness,
       :edit_policy,
       config_env() != :test and System.get_env("HARNESS_EDIT_POLICY") in ~w(1 true)

# The progress-aware rerun guard (`Harness.Loop.RerunProgress`): HARNESS_RERUN_GUARD=progress
# upholds the package's `rerun_failing` kill only when the failing set and the output of the last four reruns
# are unchanged (a workspace change by a tool that is not edit-class, `shell` or `run`, between the reruns does
# not reset the package's count). Edit-class tools, `apply_edit` included, are derived from the tool declarations
# for every run (`Harness.Loop.ToolClasses`), switch or not.
# Default unset: the package's guard, unchanged. Test ignores the variable; tests set the config.
config :harness,
       :rerun_guard,
       if(config_env() != :test,
         do: if(System.get_env("HARNESS_RERUN_GUARD") == "progress", do: :progress)
       )

# Replayed reasoning (`Harness.AgentRuntime.prepare_messages/2`): HARNESS_REASONING_REPLAY=drop leaves every
# earlier assistant turn's reasoning out of the conversation sent to the model, on every call (the package
# leaves it out only when the instructions or tools changed). HARNESS_REASONING_REPLAY=keep:N keeps the
# reasoning of the latest N to 2N-1 assistant turns and drops the rest, in blocks of N turns (the prefix
# breaks once per N turns, not every call). At the peak call of the long cloud-27B runs it
# is 42-50% of the input (docs/design/direction-v2-remainder.md). The conversation sent stays prefix-stable
# call to call, so the provider's cache is unaffected after the first call.
# Default unset: the package's behaviour, unchanged. Test ignores the variable; tests set the config.
config :harness,
       :reasoning_replay,
       if(config_env() != :test,
         do:
           case System.get_env("HARNESS_REASONING_REPLAY") do
             "drop" ->
               :drop

             "keep:" <> n ->
               case Integer.parse(n) do
                 {n, ""} when n > 0 -> {:keep, n}
                 _ -> raise "HARNESS_REASONING_REPLAY=keep:N needs a positive integer N"
               end

             _ ->
               nil
           end
       )

# The context window the loop works to (`Harness.AgentRuntime.prepare_messages/2`: the fold, the nudge and
# the window guard). HARNESS_CONTEXT_WINDOW=<tokens> overrides it; unset, the active registry model's own
# window is used (`Harness.AgentRuntime.context_window/0`), else 262144. Test ignores the variable; tests
# set the config.
if config_env() != :test do
  case System.get_env("HARNESS_CONTEXT_WINDOW") do
    nil ->
      :ok

    value ->
      case Integer.parse(value) do
        {n, ""} when n > 0 -> config :harness, :loop, context_window: n
        _ -> raise "HARNESS_CONTEXT_WINDOW must be a positive integer, got #{inspect(value)}"
      end
  end

  # HARNESS_SUPERVISION=observe|steer|stop (`Harness.Loop.DeadEnd`): what is done when a run keeps meeting
  # the same failing result or the same write-scope refusal. Default observe: telemetry only.
  case System.get_env("HARNESS_SUPERVISION") do
    nil -> :ok
    "" -> :ok
    s when s in ~w(observe steer stop) -> config :harness, :supervision, String.to_atom(s)
    other -> raise "HARNESS_SUPERVISION must be observe, steer or stop, got #{inspect(other)}"
  end

  # HARNESS_WINDOW_GUARD=off turns the window guard off (the A/B arm that shows what it changes).
  if System.get_env("HARNESS_WINDOW_GUARD") == "off",
    do: config(:harness, :loop, window_guard: false)
end

# The S2 observation compiler's proposed answers (`Harness.Intent.Observation`,
# appended by `Harness.AgentRuntime.prepare_messages/2`). The journal-replay
# hit rate over the draw 4/draw 5 corpora (docs/design/intent-plane.md) put it in
# the band that ships behind this flag.
# Test ignores the variable: the suite stays hermetic, and tests that
# exercise the wiring set the config explicitly.
config :harness,
       :observation_intent,
       config_env() != :test and System.get_env("HARNESS_OBSERVATION_INTENT") in ~w(1 true)

# The S3 induced coder-prompt block (`Harness.Induction.CoderPrompts`):
# whether a recorded accepted clause set may enter the coder instructions
# at the seed rotation (`:coder_clauses_set` names it — clauses + the
# block version). Proposal-only: nothing enters the prompt without a
# passed A/B and a person recording the set. Default OFF unless the A/B
# verdict earns the default-ON flip; test ignores the
# variables: the suite stays hermetic, and tests that exercise the wiring
# set the config explicitly.
config :harness,
       :coder_clauses,
       config_env() != :test and System.get_env("HARNESS_CODER_CLAUSES") in ~w(1 true)

config :harness,
       :success_patterns,
       config_env() != :test and System.get_env("HARNESS_SUCCESS_PATTERNS") in ~w(1 true)

# The command catalog: whether a seed rotation publishes the
# intent-level `run` tool in place of raw `shell` (`Harness.Action.Catalog`
# declares the verbs; `Harness.Action.Run` composes and executes). Default
# ON since the confirming draw (the rule stated before it was met on all 11 cells);
# HARNESS_ACTION_CATALOG=0 (or false) keeps the raw `shell` tool. Test
# ignores the variable and is always off: the suite stays hermetic, and
# tests that exercise the wiring set the config explicitly.
config :harness,
       :action_catalog,
       config_env() != :test and System.get_env("HARNESS_ACTION_CATALOG") not in ~w(0 false)

# The strict tool lane: catalog verbs only, `mix eval` refused, and
# child processes in a cleaned environment (`env -i`, the session's variables
# kept out). Off by default; HARNESS_STRICT_PROFILE=1 turns it on — what a
# bench arm sets as its single variable. Test ignores the variable: the suite
# is hermetic, and tests that exercise the profile set the config explicitly.
config :harness,
       :strict_profile,
       config_env() != :test and System.get_env("HARNESS_STRICT_PROFILE") in ~w(1 true)

# The Ash introspection tools (the daemon-backed ash_* cards): the seed
# publishes them by default; HARNESS_NO_INTROSPECT=1 (or true) withholds them
# for a run — the bench's legibility arm. Test ignores the variable and is
# always ON: the suite exercises the daemon tools.
config :harness,
       :introspection_tools,
       config_env() == :test or System.get_env("HARNESS_NO_INTROSPECT") not in ~w(1 true)

closed_child_view_setting =
  case System.get_env("HARNESS_CLOSED_CHILD_VIEW") do
    "required" -> "required"
    value when value in ~w(1 true) -> true
    _ -> false
  end

config :harness,
       :closed_child_view,
       config_env() != :test and closed_child_view_setting

config :harness,
       :closed_child_view_caches,
       System.get_env("HARNESS_CLOSED_CHILD_VIEW_CACHES", "")
       |> String.split(":", trim: true)

# Acceptance signing (the landing-to-default-branch boundary): the host's
# allowed-signers file at ONE fixed path, read from the filesystem rather than
# the environment — an agent controls its own environment and must not be able
# to point the boundary anywhere else (review of #248, point 6). The principal
# comes from a sibling file (one line); the namespace is fixed. The signature
# module refuses a file or directory the harness user can write, so a
# mis-installed boundary is no boundary: nothing lands to the default branch.
# The owner installs both files as root:
#   install -m 0444 -o root allowed_signers /etc/ash-coding-harness/allowed_signers
#   install -m 0444 -o root acceptance_principal /etc/ash-coding-harness/acceptance_principal
#   chown root:root /etc/ash-coding-harness && chmod 0555 /etc/ash-coding-harness
signing_dir = "/etc/ash-coding-harness"

if File.exists?(Path.join(signing_dir, "allowed_signers")) and
     File.exists?(Path.join(signing_dir, "acceptance_principal")) do
  {:ok, principal_text} = File.read(Path.join(signing_dir, "acceptance_principal"))
  principal = String.trim(principal_text)

  config :harness, :acceptance_signing, %{
    allowed_signers: Path.join(signing_dir, "allowed_signers"),
    principal: principal,
    namespace: "harness-landing"
  }
end

# The sandbox SSH transport: host config only — the runner's address, key
# file and known_hosts file come from the environment, never the repository.
# Without them no sandbox transport is configured and sandbox checks are left
# out (Harness.Mission.Sandbox: no transport, no sandbox).
if System.get_env("HARNESS_SANDBOX_SSH_HOST") not in [nil, ""] do
  config :harness, :sandbox_ssh, %{
    host: System.get_env("HARNESS_SANDBOX_SSH_HOST"),
    port: String.to_integer(System.get_env("HARNESS_SANDBOX_SSH_PORT") || "22"),
    user: System.get_env("HARNESS_SANDBOX_SSH_USER") || "sbx-gate",
    identity_file: System.get_env("HARNESS_SANDBOX_SSH_KEY"),
    known_hosts_file: System.get_env("HARNESS_SANDBOX_SSH_KNOWN_HOSTS"),
    live_repo: System.get_env("HARNESS_SANDBOX_LIVE_REPO")
  }

  config :harness, :sandbox_transport, Harness.Mission.Sandbox.Ssh
end

# GitHub work reads/import: the host's allow-list of repositories and the
# read-only token, read here from the environment and unset by default. An
# empty repository list permits none. The token is never a CLI argument, never
# printed and never included in an error; unset means the import command says
# "not configured". The pinned transport does not expose a rate-limit header
# today, so the command prints one only if a future transport adds it.
github_work_token = System.get_env("HARNESS_GITHUB_WORK_TOKEN")

github_work_repos =
  System.get_env("HARNESS_GITHUB_WORK_REPOS", "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))

config :harness, :github_work,
  repos: github_work_repos,
  token:
    if(is_binary(github_work_token) and github_work_token != "", do: github_work_token, else: nil)

if is_binary(github_work_token) and github_work_token != "" do
  config :ash_operations_github, AshOperationsGithub.Transport,
    token: github_work_token,
    api: System.get_env("HARNESS_GITHUB_API") || "https://api.github.com"
end
