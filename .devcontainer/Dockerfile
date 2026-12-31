# Ash Enterprise coding harness — devcontainer image.
#
# Reproduces the devenv.nix environment for machines without nix (a Docker
# Desktop host). The toolchain pin MUST track devenv.nix:
#   Elixir 1.20.5 on OTP 28.5.0.9
#
# The pairing was validated against a known crash class before
# This Elixir/OTP pairing is the version verified stable on this
# dependency tree (see devenv.nix and vendor/PINS.md); the hexpm image
# ships it prebuilt.
FROM hexpm/elixir:1.20.5-erlang-28.5.0.9-debian-bookworm-20261123

# Runtime dependencies of the harness and its vendored extensions:
#   git   — the acceptance scripts + mission locks
#   curl  — health probes
#   jq    — script glue
#   libxml2(-utils) — xmllint: boxic_dmn shells out to it at runtime
#   locales — C.UTF-8 (devenv.nix sets LANG the same way)
#   postgresql-client — psql: the nix postgresql_18 package ships client +
#   server in one; the hexpm image has neither, so the client comes from apt
#   build-essential — make/gcc: NIF deps (bcrypt_elixir) compile at deps.get
#   bubblewrap — bwrap: the closed child view's sandbox probe
#   openssh-client — ssh-keygen: landing acceptance signatures (the test
#   setups generate signing keypairs; ssh-keygen -Y verify at landing)
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        git curl jq libxml2 libxml2-utils locales postgresql-client procps ripgrep \
        build-essential bubblewrap openssh-client \
    && rm -rf /var/lib/apt/lists/* \
    && locale-gen C.UTF-8 2>/dev/null || true

# Expert 0.1.11 (the official Elixir LSP): same release binary + sha256 pin
# as devenv.nix (x86_64-linux). Consumers: omp's lsp tool, serena.
# 0.1.11, not 0.1.10: 0.1.10 shadows the project's mint with its own (expert#910).
ARG EXPERT_VERSION=0.1.11
ARG EXPERT_SHA256=59435e56710dcacae26062a7c8b43913f04c2b9cb1d3bc8a229fa47421e30ab4
RUN curl -fsSL -o /usr/local/bin/expert \
        "https://github.com/expert-lsp/expert/releases/download/v${EXPERT_VERSION}/expert_linux_amd64" \
    && echo "${EXPERT_SHA256}  /usr/local/bin/expert" | sha256sum -c - \
    && chmod +x /usr/local/bin/expert

# The `devenv` shim: makes `devenv shell -- ...` work inside the container
# exactly as it does under nix devenv, so every existing script and doc keeps
# working. The enter logic itself lives in the repo (.devcontainer/devenv-enter.sh).
COPY bin/devenv-shim.sh /usr/local/bin/devenv
RUN chmod +x /usr/local/bin/devenv

# omp 19.4.0 — the incumbent coding harness, run in-container for the
# same-model A/B bench (scripts/bench-ab.sh). Same pin discipline as expert:
# release asset + sha256 (the asset is the bare binary).
ARG OMP_VERSION=19.4.0
ARG OMP_SHA256=2f1c455f5c29d349608971fbb0f2b188e94868924fd447ef5107ac43209463f5
RUN curl -fsSL -o /usr/local/bin/omp \
        "https://github.com/can1357/oh-my-pi/releases/download/v${OMP_VERSION}/omp-linux-x64" \
    && echo "${OMP_SHA256}  /usr/local/bin/omp" | sha256sum -c - \
    && chmod +x /usr/local/bin/omp
# The ash-local bench profile — a local machine's daily driver
# models.yml/config.yml (auth: none throughout, no secrets), committed so the
# bench is reproducible.
COPY harness/priv/bench/omp-profile/ /root/.omp/profiles/ash-local/agent/

# Machine-local state (mix/hex caches, erlang history) lives in /state — a
# named volume in docker-compose.yml, so it survives image rebuilds the way
# .devenv/state survives on the nix hosts.
ENV LANG=C.UTF-8 \
    MIX_HOME=/state/mix \
    HEX_HOME=/state/hex \
    HARNESS_STATE=/state \
    PGHOST=postgres \
    HARNESS_DB_HOST=postgres \
    PGPORT=5432 \
    PGDATABASE=harness_dev \
    DB_USER=postgres \
    DB_PASSWORD=postgres \
    HARNESS_LOCAL_URL=http://localhost:8080/v1 \
    HARNESS_JUDGE_URL=http://localhost:8080 \
    HARNESS_EMBED_URL=http://localhost:8080

WORKDIR /workspace
CMD ["bash"]
