# Ash Enterprise coding harness — development environment.
#
# nixpkgs is pinned to a fixed revision (see vendor/PINS.md) so that
# evaluation is identical on this host and inside the devcontainer.
# Changing the pin requires re-running `devenv up`; the Postgres data
# directory survives (it is plain cluster data, not nix state).
#
# Pinned nixpkgs revision: this pairing (Elixir 1.20.5 / OTP 28.5.0.9) is
# the version verified stable on this dependency tree; older pairings
# (1.20.3 / 28.4.3) showed non-deterministic BEAM crashes. The rev
# stays, and the toolchain is now the current nixpkgs mainline pair,
# rebuilt on top of this rev (1.20.5 on OTP 28.5.0.9 — below, and in
# vendor/PINS.md).
{ lib, config, ... }:

let
  # Hoisted so the elixir override below can import a builder file from the
  # pinned source: this rev's `1.20.nix` is frozen at 1.20.3, so 1.20.5
  # comes from re-importing the same generic-builder at the new version.
  pkgsSrc = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/3297d2ccc6768c8bc31720b7c7d6bd2194446ae5.tar.gz";
    # NAR hash of the *unpacked* source tree (nix computes this after its
    # store-path fixup; it is NOT the sha256 of the tarball bytes — the
    # first attempt with the tarball hash is how that was discovered).
    sha256 = "sha256-WJLsqg9FUFF58DaIzeASIXX5oCNILTqVdlVSZ5F2IPg=";
  };
  pkgs = import pkgsSrc { };

  # nixpkgs 26.x replaced the frozen `beam.packages` namespace with per-OTP
  # sets: `beam.interpreters` holds the interpreters, and the latest
  # (erlang_28) pairing is what the `beam` set's `interpreters` exposes as
  # `elixir` / `elixir_1_20` built against that Erlang.
  beam = pkgs.beam;

  # Toolchain pin: Elixir 1.20.5 on OTP 28.5.0.9 — the pairing verified
  # stable on this dependency tree. Older pairings (1.20.3 on OTP 28.4.3,
  # and 1.20.4) crash non-deterministically mid-compile (v3_core "bad tag
  # for 0x80", SSA asserts) on this tree.
  #
  # nixpkgs at this rev ships 28.5.0.5 (the crashing-era build) as
  # `erlang_28`, so the exact 28.5.0.9 is a source override: `version`/
  # `hash` are builder arguments of the erlang generic-builder (it fetches
  # the `OTP-${version}` GitHub tag with that hash), so `.overrideAttrs`
  # rebuilds 28.5.0.9 completely. (`.override` would be a silent no-op —
  # it only replaces drv inputs; version/hash are not inputs.) Hash = the
  # fetchFromGitHub NAR of the OTP-28.5.0.9 tag, realized through this
  # rev's own fetch machinery — the same code path reproduces
  # nixpkgs' 28.5.0.5 pin byte-for-byte, which is what makes the new one
  # trustworthy.
  erlang_28_5_0_9 = beam.interpreters.erlang_28.overrideAttrs (old: {
    version = "28.5.0.9";
    hash = "sha256-B1WaKO6qCSn/P+c8vShivC1LoRXV/AHGtlG7M7jwWIk=";
  });

  # Elixir 1.20.5: this rev's `1.20.nix` is frozen at 1.20.3 (that is why
  # this rev was chosen), so 1.20.5 re-imports the same generic-builder at
  # the new version. The level-2 args come from `pkgs` via callPackage;
  # only `erlang` is overridden. Hash = the fetchFromGitHub NAR of the
  # v1.20.5 tag, realized through this rev's own fetch machinery
  # (it matches the independent git-clone NAR — the elixir tree
  # is fetch-mechanism-insensitive, unlike the OTP tree's symlinks).
  elixir = pkgs.callPackage
    (import "${pkgsSrc}/pkgs/development/interpreters/elixir/generic-builder.nix" {
      version = "1.20.5";
      hash = "sha256-MsRNaWAQ05ysL3hOqpfhm//tRNL0Z4Ia/NfEWEQfEWE=";
      minimumOTPVersion = "27";
      maximumOTPVersion = "29";
    })
    { erlang = erlang_28_5_0_9; };

  # devenv's per-project state directory (`.devenv/state`). Everything mutable
  # and machine-local lives under here so the project is reproducible and
  # `rm -rf .devenv` is a genuine clean slate.
  stateDir = config.devenv.state;
in
{
  name = "ash-enterprise-coding-harness";

  # ---------------------------------------------------------------------------
  # Languages
  #
  # Elixir 1.20.x paired with OTP 28 (owner decision, programme P1: the
  # ash_operations front edge declares 1.20 / OTP 27–28). All vendored
  # extensions' mix.exs requirements (`~> 1.20`, `~> 1.18`, `~> 1.17`) are
  # satisfied by the 1.20.x line.
  # ---------------------------------------------------------------------------

  languages.elixir = {
    enable = true;
    # The local `elixir` binding (above) is 1.20.5 rebuilt against
    # `erlang_28_5_0_9` (OTP 28.5.0.9 — the verified pairing).
    # The bare `beam.interpreters.elixir_1_20` is 1.20.3 built against
    # 28.5.0.5, the crashing-era build — a language `package` that ignores
    # the binding is how the old version bug hid for two build attempts
    # (the profile closure showed erlang-28.5.0.5).
    package = elixir;

    # Expert (expert-lsp/expert), the official Elixir language server. Its
    # consumers: omp's native `lsp` tool and serena (.mcp.json; it uses an
    # `expert` on PATH before downloading its own).
    #
    # The upstream release binary, not nixpkgs. 0.1.11, not 0.1.10: 0.1.10
    # loads its own un-namespaced mint 1.7.1, which shadows the project's
    # mint, so the project build fails and Expert reports no diagnostics
    # (expert-lsp/expert#910, fixed in 0.1.11 by #911). Each asset is pinned
    # to its sha256 from the release's expert_checksums.txt.
    #
    # Expert compiles its engine with the *project's* elixir, so it must run
    # with the devenv shell's PATH and MIX_HOME — bin/devenv-exec arranges
    # that for stdio clients. It builds into .expert/ (gitignored), never
    # _build/.
    lsp = {
      enable = true;
      package =
        let
          version = "0.1.11";
          base = "https://github.com/expert-lsp/expert/releases/download/v${version}";
          assets = {
            aarch64-darwin = { name = "expert_darwin_arm64"; sha256 = "3ee75d20b494c065856cf3aa8ff0d6ab6dec5109e10b25d4f93fca57bf94050c"; };
            x86_64-darwin = { name = "expert_darwin_amd64"; sha256 = "524977923fce54a097999b6a950aa329f219aa5279b5e6a6fedb144af06b24a3"; };
            x86_64-linux = { name = "expert_linux_amd64"; sha256 = "59435e56710dcacae26062a7c8b43913f04c2b9cb1d3bc8a229fa47421e30ab4"; };
            aarch64-linux = { name = "expert_linux_arm64"; sha256 = "742b6b1381585dc34627ac3de123d8efd2f9c57e1b56e7224802c6256c709fc8"; };
          };
          system = pkgs.stdenv.hostPlatform.system;
          asset = assets.${system} or (throw
            "devenv.nix: Expert ${version} ships no release binary for ${system}; set languages.elixir.lsp.enable = lib.mkForce false in devenv.local.nix");
        in
        pkgs.runCommand "expert-${version}"
          {
            src = pkgs.fetchurl {
              url = "${base}/${asset.name}";
              inherit (asset) sha256;
            };
            meta.mainProgram = "expert";
          }
          ''
            install -Dm755 "$src" "$out/bin/expert"
          '';
    };
  };

  # The `erlang` language module is deliberately DISABLED. It adds the
  # `rebar3` package to the environment, and rebar3 in this nixpkgs has
  # `doCheck = true` with a checkPhase that runs the full CT suite
  # (`escript ./rebar3 ct`). On this hardware that takes 3+ hours, fails
  # flakily (timetrap_timeout), and has no substitute on cache.nixos.org —
  # enabling the module turns every `devenv up` into a doomed multi-hour
  # source build. The OTP runtime itself arrives transitively through the
  # elixir package above (`erl`/`escript` stay on PATH via the closure);
  # only the module's rebar3 addition is what we avoid. Re-enable together
  # with a `rebar3` `doCheck = false` override if/when one lands upstream.
  languages.erlang = {
    enable = false;
    package = beam.interpreters.erlang_28;
    lsp.enable = false;
  };

  packages = with pkgs; [
    git
    curl
    jq
    # `xmllint`: boxic_dmn (the engine under ash_decisions) shells out to it for
    # DMN XSD validation, so it is a *runtime* dependency of anything that
    # loads a decisions model. The binary lives in libxml2's `.bin` output.
    libxml2.bin
    glibcLocales
  ];

  # ---------------------------------------------------------------------------
  # Environment
  #
  # devenv's Elixir module sets `packages` and git-hooks only — it does NOT
  # manage MIX_HOME/HEX_HOME. Without the two below, mix and hex write into
  # ~/.mix and ~/.hex and silently leak state between projects.
  # ---------------------------------------------------------------------------

  env = {
    MIX_HOME = "${stateDir}/mix";
    HEX_HOME = "${stateDir}/hex";

    # MIX_ENV is deliberately NOT set. Exporting it pins the environment for
    # every mix invocation, so `mix test` would run in :dev — config/test.exs
    # never loads, the Ecto SQL Sandbox pool is never configured, and the
    # suite dies with a sandbox ownership error. Mix defaults to :dev and
    # each task selects its own env.

    # Persistent IEx/erl shell history. The path argument must be a *quoted*
    # Erlang string, hence the nested quoting — getting this wrong silently
    # disables history rather than erroring.
    ERL_AFLAGS = "-kernel shell_history enabled -kernel shell_history_path '\"${stateDir}/erlang-history\"'";

    # Postgres connection. The OS user is the cluster superuser (initdb);
    # the `postgres` role created in initialScript below is how Ecto
    # connects. PGHOST/PGPORT are NOT set here — the postgres module defines
    # them itself, and redefining them produces a conflicting-option-types
    # evaluation error.
    PGDATABASE = "harness_dev";
    DB_USER = "postgres";
    DB_PASSWORD = "postgres";

    # Local inference endpoints. Names are used by
    # the harness runtime config; defaults are this box's topology and every
    # one is overridable per machine. Never a secret: the fleet is auth-none.
    # req_llm's openai adapter appends `/chat/completions` to base_url, so the
    # base must carry the serve's `/v1` prefix (bare host 404s).
    HARNESS_LOCAL_URL = "http://localhost:8080/v1";
    HARNESS_JUDGE_URL = "http://localhost:8080";
    HARNESS_JUDGE_LOCAL_URL = "http://127.0.0.1:11435";
    HARNESS_BONSAI_URL = "http://localhost:8080";
    HARNESS_EMBED_URL = "http://127.0.0.1:8081";

    LANG = "C.UTF-8";
  };

  enterShell = ''
    mkdir -p "$MIX_HOME" "$HEX_HOME" "${stateDir}/erlang-history"
    export PATH="$MIX_HOME/bin:$MIX_HOME/escripts:$HEX_HOME/bin:$PATH"

    # Cap open files at 65536, soft AND hard. ERTS raises its soft
    # RLIMIT_NOFILE to the hard limit at boot and sizes its fd and port
    # tables from the result. Under a systemd service the hard limit is
    # ~1.07e9 and every BEAM reserved ~4 GB in ll_alloc (OOMs seen on the
    # fleet host 2026-10-14); lowering only the soft limit does nothing
    # because ERTS raises it back.
    if [ "$(ulimit -Hn)" = unlimited ] || [ "$(ulimit -Hn)" -gt 65536 ]; then
      ulimit -n 65536
    fi

    # Resolve the port Postgres is ACTUALLY listening on.
    #
    # devenv allocates ports dynamically to avoid collisions with whatever is
    # already listening; `services.postgres.port` is a request, not a
    # guarantee, and devenv rewrites postgresql.conf but can leave the
    # exported $PGPORT at the requested value. postgresql.conf is the
    # authoritative source, so read it back (absent on a cold checkout
    # before the first `devenv up`). The vendored test suites
    # (vendor/ash_agent, vendor/ash_agent_tools) read PGPORT from the
    # environment — this is how they find the cluster.
    if [ -f "${stateDir}/postgres/postgresql.conf" ]; then
      _pgport="$(sed -n 's/^port = \([0-9]\+\).*/\1/p' "${stateDir}/postgres/postgresql.conf" | tail -n1)"
      [ -n "$_pgport" ] && export PGPORT="$_pgport"
      unset _pgport
    fi

    # An empty provider key is worse than an absent one (ReqLLM reports the
    # provider as configured, then fails the request). Drop empties.
    for _key in ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY GOOGLE_API_KEY; do
      [ -z "''${!_key}" ] && unset "$_key"
    done
    unset _key
  '';

  # ---------------------------------------------------------------------------
  # PostgreSQL
  #
  # `devenv up` runs INFRASTRUCTURE ONLY — currently just Postgres. Application
  # processes (the harness, daemons) are supervised where it matters (P3
  # DaemonRegistry) and run interactually otherwise; a supervised Phoenix
  # would take the _build lock and block every `mix compile`/`mix test`.
  # ---------------------------------------------------------------------------

  services.postgres = {
    enable = true;
    # PostgreSQL 18: the ash_evidence floor and matches the host client
    # (18.6). Changing the package requires reinitializing the data
    # directory: `rm -rf .devenv/state/postgres`.
    package = pkgs.postgresql_18;

    # pgvector for the memory v1 embeddings store (P4). The extension is
    # compiled into the server image; it is only *installed* into a
    # database when the harness asks for it, so this costs nothing for
    # suites that never use it.
    extensions = extensions: [ extensions.pgvector ];

    listen_addresses = "127.0.0.1";

    # A preference, not a promise: devenv shifts this if the port is taken
    # (host Postgres is inactive on this box; with devcontainer host
    # networking the container sees the host's listeners).
    port = 5432;

    initdbArgs = [ "--locale=C" "--encoding=UTF8" ];

    # initdb makes the *OS user* the cluster superuser, so the conventional
    # `postgres` role has to be created explicitly, together with `devenv`,
    # the username the postgres module defaults to for its health checks and
    # initialDatabases: without it the 2.4.0 daemon health check fails with
    # `role "devenv" does not exist` every 10s and `up` gives up after 120s.
    # Auth is the module's default trust hba, so no passwords. Runs only on
    # first init (initdb refuses a non-empty directory), so no IF NOT EXISTS;
    # a `''` nix string cannot hold SQL's doubled quotes, and a live cluster
    # is fixed up by hand.
    initialScript = ''
      CREATE ROLE postgres SUPERUSER LOGIN;
      CREATE ROLE devenv SUPERUSER LOGIN;
    '';

    # The harness app's databases plus the two vendored test hosts. The
    # vendor suites also self-provision (storage_up) — pre-creating is just
    # faster and deterministic.
    initialDatabases = [
      { name = "harness_dev"; }
      { name = "harness_test"; }
      { name = "ash_agent_test"; }
      { name = "ash_agent_tools_test"; }
    ];

    settings = {
      shared_buffers = "256MB";
      max_connections = 200;
      log_connections = false;
      log_statement = "none";
      # Disposable dev/test cluster: trade durability for suite speed.
      fsync = false;
      synchronous_commit = false;
      full_page_writes = false;
    };
  };
}
