# The runner image for the competency-question sandbox: one image for the builder container and the
# grading container (scripts/cq-sandbox.sh). What separates them is how each is started (mounts,
# network, credentials), not the image.
#
# The base is pinned by digest. It is the toolchain the harness pins (Elixir 1.20.5 on OTP 28.5.0.9,
# as in .devcontainer/Dockerfile and devenv.nix), so a harness checkout compiled on the host loads
# in the container unchanged.
ARG BASE=hexpm/elixir:1.20.5-erlang-28.5.0.9-debian-bookworm-20261123@sha256:952fb0856d72a60bd253b9fcf59ff09e8fa791183774aa966f25041c6c61e8b5
FROM ${BASE}

# git: the coding kit's git subcommands and builds that use git; curl: probes; ca-certificates: TLS to
# the model endpoint. The installed versions are written into the image (dpkg list below), so a
# rebuild that resolves different packages shows in the image, not silently.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/cq-sandbox \
    && dpkg-query -W -f '${Package}\t${Version}\n' > /etc/cq-sandbox/packages.tsv

# One unprivileged user. The container is started with --user <owner of the worktree>, so this
# account only gives that uid a name and a home; nothing runs as root.
RUN groupadd -g 1000 runner && useradd -m -d /sandbox/runner -u 1000 -g 1000 -s /bin/bash runner

ENV LANG=C.UTF-8 \
    GIT_TERMINAL_PROMPT=0 \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=safe.directory \
    GIT_CONFIG_VALUE_0=*
WORKDIR /work
CMD ["bash"]
