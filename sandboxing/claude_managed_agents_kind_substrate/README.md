# Claude Managed Agents on a Kind-hosted Substrate Cluster

[Claude Managed Agents](https://platform.claude.com/docs/en/managed-agents/self-hosted-sandboxes)
self-hosted sandbox work — the bash/file/skill tool calls a Claude agent
makes — runs inside isolated [Agent
Substrate](https://github.com/agent-substrate/substrate) gVisor actors on a
**local kind cluster** instead of GKE. The agent (and the person driving it)
stays wherever it is; every tool call executes inside a snapshot-resumable
sandbox actor on your laptop.

This is the [claude-managed-agents
repo](https://github.com/agent-substrate/claude-managed-agents)' own quickstart
restated for kind: nothing upstream is modified, and everything
demo-specific lives in this directory.

## How it works

```
┌───────────────────────┐  poll & ack  ┌──────────────────────┐
│ Claude Managed Agents │ ◄─────────── │ Controller           │
│ (Anthropic cloud)     │              │ (ate-ant controller) │── in-cluster ──┐
└───────────────────────┘              └───┬──────────────────┘   Valkey queue │
            ▲                              │ resume / suspend                   │
            │ tool results,                ▼                                    │
            │ heartbeats        ┌─────────────────────┐   ┌─────────────────┐  │
            └────────────────── │ Actor (ate-ant run)  │ ─ │ gVisor worker   │  │
                                │ bash / files / skills│   │ (WorkerPool)    │  │
                                └──────────┬──────────┘   └─────────────────┘  │
                                           │ egress via gateway:                │
                                           │ ANTHROPIC_ENVIRONMENT_KEY injected │
                                           │ from the ate-ant-creds Secret      │
                                           └────────────────────────────────────┘
```

The actor never holds the real Anthropic environment key: it sends a
placeholder bearer token, and the substrate egress gateway replaces it (per
actor EgressPolicy the controller creates) with the key resolved by the
Kubernetes Secrets credential provider. Actors suspend when idle — their
memory + filesystem checkpoint to object storage — and resume in well under a
second when the next tool call arrives.

## What "on kind" changes vs. the upstream GKE quickstart

The upstream quickstart is GKE-shaped in three places. Everything else —
manifests, credential injection, atespace/access-policy, the ActorTemplate
flow — is identical.

| Upstream (GKE) | This demo (kind) |
| --- | --- |
| Images built and pushed to `gcr.io/$GOOGLE_CLOUD_PROJECT` via `make images` | Same images built and pushed to the kind local registry (`localhost:5001`) that `hack/create-kind-cluster.sh` starts; kind nodes are pre-wired to pull from it |
| GCS snapshot bucket `gs://$PROJECT/ate-ant/` + `--snapshot-transfer-gsa-name` for the transfer service account | The in-cluster rustfs (S3-compatible) service the kind profile installs; the template's snapshot prefix is `gs://ate-snapshots/ate-ant/` (the `gs://` scheme is just how kind addresses rustfs — no GSA, no cloud) |
| `ate-setup deploy ate-system` against GKE | `ATE_INSTALL_KIND=true go run ./cmd/ate-setup deploy ate-system` with the same extra flags: `--credential-provider='{"name":"k8s.io"}'`, the ate-ant `router-client` SPIFFE ID in `--ingress-allowed-spiffe-ids`, and `--preview=PerTemplateSnapshotLocation` |
| 3 pre-warmed workers / 3 controller replicas | `--replicas 1` (single kind node) |

**Podman on macOS.** When `docker` is the podman shim (no Docker Desktop;
podman machine + applehv), three upstream assumptions break, and `setup.sh`
handles all of them automatically:

| Upstream assumption | Podman reality | What the demo does |
| --- | --- | --- |
| `docker` speaks the Docker API (kind needs it) | The shim only wraps the podman CLI | Discovers the podman machine's docker-compatible socket and exports `DOCKER_HOST`; kind then enables its podman provider |
| The local registry publishes on both `127.0.0.1:5001` and `[::1]:5001` | Rootless podman rejects the dual publish ("address already in use") | Pre-creates the registry with a single IPv4 mapping; the upstream script detects it and skips its own |
| `docker buildx build --push --metadata-file` builds envoy-dataplane | `podman build` has neither `--push` nor `--metadata-file` | Puts `bin/podman-compat/docker` in front of `docker`; it translates that one invocation into `podman build` + `podman push --digestfile` (and reports the registry's digest, which podman's `image inspect` RepoDigests can disagree with) |

Two more environment hazards the scripts defend against: a host HTTP proxy
(kind propagates it into the nodes, where a host-loopback proxy is
unreachable — the cluster is created with the proxy env stripped, and
`NO_PROXY` gains `kind-registry,localhost,127.0.0.1`), and a stale
`kubectl-ate` from another substrate version on your PATH (it speaks an API
the pinned control plane rejects; `setup.sh` always reinstalls the pinned
one). `deploy-ate-ant.sh` also pushes the ate-ant image with
`podman push --tls-verify=false`, since the shim otherwise attempts HTTPS
against the plain-HTTP local registry.

**Version pinning.** Everything substrate-side — the cluster scripts,
`ate-setup deploy`, `kubectl-ate`, and the `ateworker-gvisor` image the
WorkerPool runs — is built from a git worktree pinned to the substrate
version that `claude-managed-agents/go.mod` compiles against
(`v1.0.0-rc.1` at the time of writing). The worktree is created under
`~/.cache/kagenti-demos/claude-managed-agents-kind/substrate` from your
substrate clone (fetching the tag from the public repo first if your clone is
a fork without it), so your checkout is never moved. Override with
`SUBSTRATE_REV` (or `SUBSTRATE_REV=HEAD` to build your checkout as-is,
accepting version skew).

## Prerequisites

- **Repos**: `substrate` and `claude-managed-agents` cloned as siblings —
  by default at `../../../agent-substrate/{substrate,claude-managed-agents}`
  relative to this directory (override in `env.sh`).
- **Tools**: Docker (running) — or a podman machine behind the `docker` shim,
  which the scripts detect and accommodate (see "Podman on macOS" below) —
  Go 1.24+, `kubectl`. `kind` and `kubectl-ate` are managed/installed by the
  scripts.
- **Anthropic managed-agents credentials** (only for the second half):
  `ANTHROPIC_API_KEY`, `ANTHROPIC_ENVIRONMENT_ID`,
  `ANTHROPIC_ENVIRONMENT_KEY` — see [Creating a Self-Hosted
  Environment](https://platform.claude.com/docs/en/managed-agents/self-hosted-sandboxes#create-an-environment).
  The kind install runs fine without them.

## Setup

```bash
cp env.sh.example env.sh   # then edit repo paths / overrides if needed
./setup.sh
```

`setup.sh` does the kind install (no Anthropic credentials needed):

1. Resolves the substrate pin from `claude-managed-agents/go.mod` and
   materializes the worktree.
2. Creates the kind cluster + local registry (kept if it already exists;
   `RECREATE_CLUSTER=1` rebuilds — note this **deletes** any same-named
   cluster).
3. Deploys substrate with the k8s.io credential provider, the ate-ant
   `router-client` SPIFFE ID in the ingress allowlist, and the
   `PerTemplateSnapshotLocation` preview gate.
4. Installs `kubectl-ate` from the pinned worktree.
5. Deploys the counter demo and drives two POSTs through the atenet router
   (`RUN_SMOKE=1`, default): the counter must increment, proving rustfs
   snapshot storage, actor suspend/resume, and the router ingress path all
   work on kind.

Expect the first run to take a while — it pulls ~600 MB of third-party images
onto the kind node and builds the substrate control plane with ko.

## After a reboot

Nothing is lost on reboot — the podman VM disk keeps the kind cluster, the
local registry, and every image already pulled or pushed — but two things do
not come back on their own, and `./setup.sh` handles both:

1. The **podman machine** is stopped after a reboot; the script starts it
   before anything else needs `docker`.
2. The **kind node and registry containers** stay stopped inside it (podman
   does not honor `--restart` across machine restarts); the script starts
   them and waits for the Kubernetes API to answer.

So after a reboot, just re-run `./setup.sh`: it detects the existing cluster,
brings it back up, waits for the substrate pods to settle, and skips
everything that is already in place. (`kubectl ate proxy` sessions and any
other port-forwards, of course, need to be restarted by hand.)

> [!WARNING]
> **Known issue (unresolved):** after one reboot, the recovered cluster came
> back healthy but `kubectl ate` calls failed with
> `Unauthenticated: invalid bearer token` — ate-api-server rejected
> kube-apiserver-minted tokens even though the token, issuer, and JWKS all
> verified correctly when checked by hand. In-cluster mTLS callers were
> unaffected. Root cause not determined. If the smoke test fails with that
> error after a reboot, recover with a fresh cluster:
>
> ```bash
> RECREATE_CLUSTER=1 ./setup.sh
> ```

## Deploy ate-ant

Once you have the Anthropic environment credentials:

```bash
export ANTHROPIC_API_KEY="sk-ant-..."
export ANTHROPIC_ENVIRONMENT_ID="env_..."
export ANTHROPIC_ENVIRONMENT_KEY="..."
./deploy-ate-ant.sh
```

This publishes `ateworker-gvisor` (ko, from the pinned worktree) and the
`ate-ant` image (Docker, native kind-node arch) to the local registry, applies
the ate-ant manifests (namespace, `ate-ant-creds` Secret, Valkey, WorkerPool,
controller Deployment), restarts the credential provider so it picks
up the new namespace policy, creates the `ate-ant` atespace with an `editor`
binding for the controller's `router-client` ServiceAccount, and registers the
ActorTemplate with its snapshot prefix in rustfs.

## Run an agent

From your `claude-managed-agents` checkout, first open a watch window for the
actors:

```bash
osascript -e 'tell application "Terminal"
  do script "watch -n 2 kubectl ate get actors -a ate-ant"
end tell'
```

Then run the agent:

```bash
go run ./examples/agent --prompt "Run 'uname -a' in bash and show the output."
```

A session is created on the self-hosted environment; the controller sees the
pending work, resumes (or creates) an actor, and the tool call executes inside
the gVisor sandbox. The command prints the session URL — open it in
platform.claude.com to watch the agent work.

## What to watch

```bash
# Actors appear as the controller picks up work, and suspend when idle.
kubectl ate get actors -a ate-ant

# The controller's view: polling, resuming, dispatching.
kubectl logs -n ate-ant -l app=ate-ant-controller -f

# Pre-warmed gVisor workers, each multiplexing actors.
kubectl -n ate-ant get workerpool ate-ant-workerpool -o yaml

# Snapshots land in rustfs under the ate-ant/ prefix.
kubectl -n ate-system logs deploy/ate-api-server | grep -i snapshot
```

Things worth pointing out while demoing:

- **Tool calls run in the sandbox, not on your laptop.** Ask the agent to
  `uname -a` / `cat /etc/os-release` — the actor image is Ubuntu noble with
  bash, git, ripgrep, etc. (see its Dockerfile).
- **The environment key never enters the actor.** The actor process only ever
  sees the placeholder token; the egress gateway swaps in the real key
  mid-flight (per-actor EgressPolicy, created by the controller).
- **Idle actors release their worker.** Leave the session idle and the actor
  suspends — memory + filesystem checkpointed to rustfs — and the next tool
  call resumes it sub-second.

## Teardown

```bash
./teardown.sh                  # demo resources only (template, atespace, namespace)
FULL_TEARDOWN=1 ./teardown.sh  # + counter demo, substrate, kind cluster & registry
```

## Files

| File | Purpose |
| --- | --- |
| `setup.sh` | Kind cluster + pinned substrate install + counter smoke test (no Anthropic creds needed) |
| `deploy-ate-ant.sh` | Images → local registry, ate-ant manifests, atespace/access-policy, ActorTemplate |
| `teardown.sh` | Partial (`./teardown.sh`) and full (`FULL_TEARDOWN=1`) teardown |
| `env.sh.example` | All knobs: repo paths, version pin, replicas, credentials |
| `bin/podman-compat/docker` | `docker` wrapper that translates `buildx build --push --metadata-file` for the podman shim (see "Podman on macOS") |

## Known limitations / notes

- The upstream integration is marked "actively hardening — expect changes";
  this demo tracks whatever your `claude-managed-agents` checkout builds.
- On Apple Silicon the kind nodes (and therefore all images) are `arm64`;
  the scripts pick the platform from `uname -m`. The upstream Makefile
  hardcodes `linux/amd64` for GKE — don't reuse its `make images` here.
- `PerTemplateSnapshotLocation` and the template's `--preview` flag are
  preview-gated; the gate is enabled by `setup.sh`'s `--preview` flag to
  `ate-setup deploy ate-system`.
- ActorTemplates are immutable: to change one (image, bucket, size), delete
  it (`kubectl ate delete actor-template ate-ant-actor-template -a ate-ant`)
  and re-run `deploy-ate-ant.sh`.
