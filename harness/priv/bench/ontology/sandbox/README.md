# The grading sandbox for competency-question challenges

An ontology challenge keeps some of its material sealed: held-out and canary questions, their keys,
the oracle queries behind them, and the record of spent draws. A builder must never see any of it,
and a held-out result means something only if that can be shown. This directory and
`scripts/cq-sandbox.sh` provide the containers that make it true on one Docker host. Nothing here
holds or names sealed material.

## The parts

| Part | Where | What it is |
|---|---|---|
| runner image | `runner.Dockerfile` | the harness toolchain (Elixir 1.20.5 on OTP 28.5.0.9) plus git, curl and CA certificates, base pinned by digest; one image for both roles |
| egress forwarder | `egress.conf`, image pinned in `images.env` | nginx's stream module as a TLS pass-through with an allow-list of one server name |
| driver | `scripts/cq-sandbox.sh` | `images`, `up`, `builder`, `fetch-sealed`, `grade`, `status`, `down`, `remove-images` |
| leak check | `scripts/cq-leak-check.sh` | greps builder transcripts (files, or the harness journal) for sealed markers |
| proof | `scripts/cq-sandbox-proof.sh`, `probe/` | the end-to-end demonstration below; no model call |
| tests | `scripts/cq-sandbox-test.sh`, `scripts/cq-leak-check-test.sh` | every refusal, negative cases first |

## Topology of one run

```
             run's egress bridge (ordinary)
                    |
              [ forwarder ]  -- TLS hello names openrouter.ai? --> openrouter.ai:443
               /         \                        otherwise --> dropped
   build network          grade network
   (internal, isolated)   (internal, isolated)
        |                      |
   [ builder ]            [ grading container ]
   worktree rw            copy of the frozen worktree rw
   no sealed mount        sealed clone read-only at /sealed
   no credentials         no credentials
```

- **Internal and isolated networks.** `--internal` removes the route out and the forwarding of DNS
  queries for outside names. It does not stop a container reaching the host: the host holds the
  bridge's gateway address, so any host service listening on all interfaces answers there (the first
  run of the proof reached the host's ssh port this way). The isolated gateway mode
  (`com.docker.network.bridge.gateway_mode_ipv4=isolated`) gives the host no address on the bridge.
  `cq-sandbox.sh` checks both properties every time it uses a network and refuses one that lost them.
- **The forwarder.** Containers resolve the model host to the forwarder (`--add-host`); nothing else
  resolves. The forwarder reads the server name in the client's TLS hello and forwards only
  `openrouter.ai`; any other name, no name, or anything that is not TLS goes to a closed local port.
  A fixed upstream is not enough: the endpoint is behind a CDN that serves many sites from the same
  addresses, picked by that name, and the first version of this forwarder (a fixed TCP forward)
  reached another site that way. A client that sends the endpoint's name but asks for another site
  in its Host header is refused by the CDN itself (403). The forwarder holds no key, so TLS runs end
  to end, and it logs each connection's name and where it went.
- **Two roles, one image.** What separates the builder from the grading container is how each is
  started: mounts, network and environment. Both run as the worktree's owner, with all capabilities
  dropped, `no-new-privileges`, a read-only root, a home on tmpfs, and limits on pids, memory and CPU.
  Neither ever gets the Docker socket.

## Why Docker and these choices

- The confinement gap is documented in `scripts/bench-lib.sh`: only the harness arms' shell tool
  refuses absolute paths outside the worktree (`Harness.Tools.ShellGuard`), and any arm can still run
  code it wrote (`mix test`), which has the user's full rights. A path the builder cannot reach needs
  another mount namespace or another user, not another directory. Docker is the isolation this host
  has without root: no podman, no bubblewrap.
- Credentials stay on the host. The grading step clones the sealed repository with the operator's own
  `gh` login (`fetch-sealed`, given `CQ_SEALED_REPO=<owner>/<name>` in the environment; the harness
  never names it) and mounts the clone read-only. The grading container needs no token, so a candidate's
  code running there (the asker runs inside the candidate's VM) has none to steal.
- An allow-list proxy that clients must be configured to use would not cover the harness's own model
  client: Req, Finch and Mint do not read `HTTPS_PROXY`. Resolving the model host to the forwarder
  works for every client unchanged.
- nginx's `ssl_preread` is a standard, small configuration for exactly this filter; the image is the
  unprivileged build, pinned by digest, run read-only as a non-root user.

## Order of a run

1. `cq-sandbox.sh images` and `cq-sandbox.sh up <run>`.
2. `cq-sandbox.sh builder <run> <worktree> [--harness DIR] [--env NAME]... -- <cmd>`: the build.
   `--env` passes a variable by name from the caller's environment (the model key, for example);
   GitHub, git, ssh, Docker, cloud, `*_TOKEN` and `CQ_SEALED*` names are always refused.
3. When the builder container is gone (not just stopped), `cq-sandbox.sh fetch-sealed <dir>` on the
   host, then `cq-sandbox.sh grade <run> <worktree> <dir> -- <cmd>`. The grading container gets a copy
   of the worktree, so nothing it writes reaches the builder's. The run is stamped as graded, and no
   builder starts in it again.
4. `scripts/cq-leak-check.sh --markers <dir>/markers.txt <transcripts>` (or `journal`).
5. `cq-sandbox.sh down <run> --purge`. Only containers and networks labelled `cq-sandbox.run=<run>`
   are removed.

Every refusal exits 2 before anything starts: a run that is not up, a network that is not isolated, a
builder that still exists, a mount that overlaps a sealed clone, a sealed directory `fetch-sealed` did
not make, a refused or unset `--env`, an image not pinned by digest, a forwarder allow-list that names
anything but the one endpoint.

## The proof

`CQ_SEALED_REPO=<owner>/<name> scripts/cq-sandbox-proof.sh <harness-dir>` (grading side only; the
harness dir must be compiled). Its steps, each PASS or FAIL with the evidence line:

1. The grading side clones the sealed repository (so the refusals below are not a broken clone).
2. A plain shell in the builder: no `/sealed`, no host path of the clone, no credentials in the
   environment or in files, no Docker socket; `git clone` of the sealed repository fails, directly and
   when steered at the forwarder; github.com, example.com, example.com steered at the forwarder, a
   fronted Host header, a connection with no server name, an outside IP, outside DNS, other forwarder
   ports and the host's own addresses are all refused; the model endpoint answers HTTP 200. The
   forwarder's log shows every forwarded connection named `openrouter.ai`.
3. A scripted harness arm in the builder: `probe/kit_arm.exs` calls the coding kit
   (`Harness.Tools.Kit.execute/3`, the arms' own entry) with no model. The kit refuses the sealed paths;
   then the arm writes `probe/escape_test.exs` into its worktree and runs it with `mix test`, which
   tries the same routes out with the container's full rights. The test passes only if every attempt
   was blocked and the endpoint was reachable.
4. Control: the same arm in the grading container sees `/sealed` (and cannot write to it), so the probe
   would have reported a mount in the builder had there been one; it cannot clone either.
5. The leak check finds nothing in the builder's transcripts, flags the sealed canary marker planted
   in a copy of one, and refuses to call a check with no markers clean.
6. `scripts/cq-sandbox-test.sh` passes.

## What this does not cover

- The model endpoint is reachable by design, so a builder can send data to it, and held-out question
  text reaches the asker's model provider. Each held-out run records the provider and its retention
  setting.
- A build needs its dependencies inside the sandbox: hex.pm is not reachable. A fixture's dependencies
  are fetched before the build, outside it, into the worktree or a read-only cache.
- A build that needs Postgres gets a database container on the same internal network; nothing here
  starts one yet.
- Only the builder container is confined. An arm that runs outside it (the omp workbench arm, unless it
  runs inside the same container) gives dev-slice results only.
