#!/usr/bin/env bash
# Kind install for the claude_managed_agents_kind_substrate demo.
#
# This is the "substrate on kind" half of the demo, runnable without any
# Anthropic credentials. It:
#
#   1. Resolves the pinned substrate revision (the one claude-managed-agents'
#      go.mod builds against) and materializes it as a git worktree, so every
#      substrate-side tool — cluster scripts, ate-setup, kubectl-ate — runs at
#      the same pinned version.
#   2. Creates the kind cluster + local registry (skipped if it already
#      exists; RECREATE_CLUSTER=1 forces a rebuild).
#   3. Installs substrate with the flags the claude-managed-agents quickstart
#      needs: the k8s.io credential provider, the ate-ant router-client
#      SPIFFE ID in the ingress allowlist, and the PerTemplateSnapshotLocation
#      preview gate.
#   4. Installs kubectl-ate from the pinned worktree.
#   5. (RUN_SMOKE=1, default) Deploys the counter demo and drives two requests
#      through the router — proving rustfs snapshot storage, actor
#      suspend/resume, and the ingress path all work on kind.
#
# The Anthropic-dependent half lives in deploy-ate-ant.sh.

set -euo pipefail

# No arguments: everything is configured through env.sh / environment
# variables. Refuse anything else so a stray flag (e.g. --help) cannot run
# this script by accident — it deletes and rebuilds the kind cluster.
if [ "$#" -gt 0 ]; then
  echo "ERROR: setup.sh takes no arguments (got: $*)." >&2
  echo "       Configure it via env.sh or environment variables; see README.md." >&2
  exit 2
fi

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
[ -f "${DEMO_DIR}/env.sh" ] && source "${DEMO_DIR}/env.sh"

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-kind}"
SUBSTRATE_REPO="${SUBSTRATE_REPO:-${DEMO_DIR}/../../../agent-substrate/substrate}"
ATE_ANT_REPO="${ATE_ANT_REPO:-${DEMO_DIR}/../../../agent-substrate/claude-managed-agents}"
SUBSTRATE_UPSTREAM="${SUBSTRATE_UPSTREAM:-https://github.com/agent-substrate/substrate.git}"
WORKTREE_DIR="${WORKTREE_DIR:-$HOME/.cache/kagenti-demos/claude-managed-agents-kind/substrate}"
RUN_SMOKE="${RUN_SMOKE:-1}"
SMOKE_PORT="${SMOKE_PORT:-18000}"
RECREATE_CLUSTER="${RECREATE_CLUSTER:-0}"
REDEPLOY_SUBSTRATE="${REDEPLOY_SUBSTRATE:-0}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"

# Ingress allowlist: the default atenet-client (kubectl ate proxy) plus the
# ate-ant controller's router-client ServiceAccount (see
# internal/manifest/manifest.go: RouterClientServiceAccount).
INGRESS_ALLOWED_SPIFFE_IDS="spiffe://cluster.local/ns/ate-system/sa/atenet-client,spiffe://cluster.local/ns/ate-ant/sa/router-client"

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }
die()  { printf '    ERROR: %s\n' "$*" >&2; exit 1; }

# Proxy hygiene: kind propagates HTTP(S)_PROXY into the node containers, so
# containerd would try to reach the local kind-registry through the proxy and
# fail ("proxyconnect ... connection refused"). Keep the registry host and
# loopback out of any configured proxy.
if [ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}${http_proxy:-}${https_proxy:-}" ]; then
  for v in NO_PROXY no_proxy; do
    case ";${!v:-};" in
      *";kind-registry;"*) ;;
      *) export "$v"="${!v:+${!v},}kind-registry,localhost,127.0.0.1" ;;
    esac
  done
  log "HTTP proxy detected; NO_PROXY=${NO_PROXY:-}"
fi

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
log "Preflight..."
command -v docker >/dev/null 2>&1 || die "docker not found (podman alone is not enough for the kind cluster)."
# `docker` may be the podman shim with its machine stopped (e.g. after a
# reboot): every docker call then fails. Start the machine before giving up.
if ! docker info >/dev/null 2>&1 && command -v podman >/dev/null 2>&1 \
   && [ -n "$(podman machine list --format '{{.Name}}' 2>/dev/null)" ] \
   && ! podman machine list --format '{{.LastUp}}' 2>/dev/null | grep -q "Currently running"; then
  log "podman machine is stopped; starting it (this is normal after a reboot)..."
  podman machine start
fi
docker info >/dev/null 2>&1 || die "docker daemon is not running."
command -v go >/dev/null 2>&1 || die "go not found."
command -v kubectl >/dev/null 2>&1 || die "kubectl not found."
[ -d "${SUBSTRATE_REPO}/.git" ] || die "SUBSTRATE_REPO '${SUBSTRATE_REPO}' is not a git clone."
[ -d "${ATE_ANT_REPO}/.git" ] || die "ATE_ANT_REPO '${ATE_ANT_REPO}' is not a git clone."
echo "    SUBSTRATE_REPO=${SUBSTRATE_REPO}"
echo "    ATE_ANT_REPO=${ATE_ANT_REPO}"

# ---------------------------------------------------------------------------
# Resolve the pinned substrate revision and materialize the worktree
# ---------------------------------------------------------------------------
# Default pin: the substrate version claude-managed-agents compiles against.
if [ -z "${SUBSTRATE_REV:-}" ]; then
  SUBSTRATE_REV="$(cd "${ATE_ANT_REPO}" && go list -m -f '{{.Version}}' go.ate.dev/substrate)"
fi
log "Substrate pin: ${SUBSTRATE_REV}"

if [ "${SUBSTRATE_REV}" = "HEAD" ]; then
  WORKTREE_DIR="${SUBSTRATE_REPO}"
  warn "SUBSTRATE_REV=HEAD: building from your checkout as-is; it may not match"
  warn "the substrate API claude-managed-agents is compiled against."
else
  if ! git -C "${SUBSTRATE_REPO}" rev-parse -q --verify "refs/tags/${SUBSTRATE_REV}^{commit}" >/dev/null 2>&1; then
    log "Tag ${SUBSTRATE_REV} missing from ${SUBSTRATE_REPO}; fetching from ${SUBSTRATE_UPSTREAM}..."
    git -C "${SUBSTRATE_REPO}" fetch --no-tags "${SUBSTRATE_UPSTREAM}" \
      "refs/tags/${SUBSTRATE_REV}:refs/tags/${SUBSTRATE_REV}" \
      || die "could not fetch tag ${SUBSTRATE_REV}. Fetch it manually or set SUBSTRATE_REV=HEAD."
  fi
  if [ ! -e "${WORKTREE_DIR}/.git" ]; then
    log "Creating pinned worktree at ${WORKTREE_DIR}..."
    mkdir -p "$(dirname "${WORKTREE_DIR}")"
    git -C "${SUBSTRATE_REPO}" worktree add --detach "${WORKTREE_DIR}" "${SUBSTRATE_REV}"
  else
    wt_rev="$(git -C "${WORKTREE_DIR}" rev-parse HEAD)"
    pin_rev="$(git -C "${SUBSTRATE_REPO}" rev-parse "refs/tags/${SUBSTRATE_REV}^{commit}")"
    [ "${wt_rev}" = "${pin_rev}" ] \
      || die "existing worktree ${WORKTREE_DIR} is at ${wt_rev}, not the pin ${pin_rev}. Remove it or set WORKTREE_DIR."
    echo "    Worktree already at ${SUBSTRATE_REV}."
  fi
fi

# ---------------------------------------------------------------------------
# Podman compatibility (macOS): kind needs the Docker API socket
# ---------------------------------------------------------------------------
# When `docker` is the podman shim there is no /var/run/docker.sock. kind
# finds the podman machine's docker-compatible API socket when DOCKER_HOST
# points at it (it then enables its podman provider automatically).
IS_PODMAN_SHIM=0
if [ -z "${DOCKER_HOST:-}" ] && [ ! -S /var/run/docker.sock ] && command -v podman >/dev/null 2>&1; then
  for m in $(podman machine list --format '{{.Name}}' 2>/dev/null); do
    sock="$(podman machine inspect "${m}" --format '{{.ConnectionInfo.PodmanSocket.Path}}' 2>/dev/null || true)"
    if [ -n "${sock}" ] && [ -S "${sock}" ]; then
      export DOCKER_HOST="unix://${sock}"
      log "docker is the podman shim; exporting DOCKER_HOST=${DOCKER_HOST}"
      break
    fi
  done
fi

# The podman shim also cannot run the `docker buildx build --push
# --metadata-file` invocation ate-setup uses for Dockerfile-based images
# (envoy-dataplane): podman build has neither flag. Put a translating wrapper
# in front of docker for the rest of this script.
# NOTE: no `grep -q` here — under `set -o pipefail` its early exit SIGPIPEs the
# large `docker version` output and fails the pipeline.
if docker version 2>/dev/null | grep "Podman Engine" >/dev/null; then
  IS_PODMAN_SHIM=1
  export REAL_DOCKER="$(command -v docker)"
  export PATH="${DEMO_DIR}/bin/podman-compat:${PATH}"
  log "using the buildx-compat docker wrapper (bin/podman-compat)"
fi

# ---------------------------------------------------------------------------
# Local registry (podman-compatible single-stack publish)
# ---------------------------------------------------------------------------
# hack/create-kind-cluster.sh publishes the registry on both 127.0.0.1 and
# [::1], which rootless podman on macOS rejects ("listen tcp4 :5001: address
# already in use"). Pre-create the container with a single IPv4 mapping
# instead — clients fall back from ::1 to 127.0.0.1 — and the upstream script
# detects a running registry with the port mapped and skips its own docker run.
reg_port="${KIND_REGISTRY_PORT:-5001}"
registry_running() {
  [ "$(docker inspect -f '{{.State.Running}}' kind-registry 2>/dev/null || true)" = "true" ]
}
if registry_running && docker port kind-registry 2>/dev/null | grep -q ":${reg_port}"; then
  echo "    Local registry already running on 127.0.0.1:${reg_port}."
elif docker inspect kind-registry >/dev/null 2>&1; then
  # The registry's images live in its container layer, so a stopped registry
  # must be STARTED, never recreated (rm would throw the images away).
  log "Starting the stopped local registry (normal after a reboot)..."
  docker start kind-registry
  # A container that exists but publishes the wrong port still has to go.
  if ! docker port kind-registry 2>/dev/null | grep -q ":${reg_port}"; then
    log "Registry does not publish port ${reg_port}; recreating..."
    docker rm -f kind-registry
    docker run -d --restart=always --label created-by=agent-substrate \
      -p "127.0.0.1:${reg_port}:5000" --network bridge --name kind-registry registry:3
  fi
else
  log "Starting the local registry on 127.0.0.1:${reg_port}..."
  docker run -d --restart=always --label created-by=agent-substrate \
    -p "127.0.0.1:${reg_port}:5000" --network bridge --name kind-registry registry:3
fi

# ---------------------------------------------------------------------------
# Kind cluster + local registry
# ---------------------------------------------------------------------------
# Containers can live in either of two podman views: the rootless machine
# API socket (what DOCKER_HOST points at when docker is the podman shim) or
# podman's default/rootful connection (what kind's podman provider uses
# when DOCKER_HOST is unset). Query BOTH views wherever existing containers
# are looked for, so a cluster created under either view is recognized and
# kept instead of being deleted and rebuilt.
cluster_exists() {
  { (cd "${WORKTREE_DIR}" && ./hack/kind.sh get clusters 2>/dev/null || true)
    (cd "${WORKTREE_DIR}" && env -u DOCKER_HOST ./hack/kind.sh get clusters 2>/dev/null || true)
  } | grep -qx "${KIND_CLUSTER_NAME}"
}

# Create the cluster. create-kind-cluster.sh DELETES any existing cluster of
# the same name first, so it doubles as the cleanup for a half-created
# cluster left by a failed attempt. (cd: it is path-based, but keep a uniform
# cwd anyway.)
#
# The cluster is created without the host's HTTP proxy env: kind propagates
# it into the node containers, where a host-loopback proxy is unreachable
# and breaks every kubelet image pull (nodes egress directly). Set
# KEEP_PROXY_FOR_KIND=1 if your nodes really must go through a proxy.
#
# KIND_EXPERIMENTAL_PRESERVE_NODES keeps the failed node container around
# instead of letting kind delete it — otherwise the etcd/apiserver logs that
# explain a failure are destroyed. The leftover node is removed by the retry
# (or by any later run, since creation deletes the cluster first).
create_cluster() {
  if [ "${KEEP_PROXY_FOR_KIND:-0}" = "1" ]; then
    (cd "${WORKTREE_DIR}" && KIND_EXPERIMENTAL_PRESERVE_NODES=true ./hack/create-kind-cluster.sh)
  else
    (cd "${WORKTREE_DIR}" && env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
      KIND_EXPERIMENTAL_PRESERVE_NODES=true ./hack/create-kind-cluster.sh)
  fi
}

if [ "${RECREATE_CLUSTER}" = "1" ] || ! cluster_exists; then
  log "Creating kind cluster '${KIND_CLUSTER_NAME}' (registry already up)..."
  # kubeadm's bootstrap client has a hard-coded 10s timeout for its first
  # write to the API server (no kind/kubeadm knob raises it). On a cold
  # podman VM — the first cluster creation after a machine restart/reboot,
  # with an empty page cache — etcd's first fsyncs can exceed it and abort
  # creation mid-flight ("unable to create ClusterRoleBinding ... context
  # deadline exceeded"). The retry runs on a warm cache, which is exactly why
  # a manual re-run always seems to fix it — so retry once automatically.
  attempt=0
  until create_cluster; do
    attempt=$((attempt + 1))
    if [ "${attempt}" -ge 2 ]; then
      die "kind cluster creation failed twice. The failed node container was kept for inspection: docker exec ${KIND_CLUSTER_NAME}-control-plane crictl ps, then crictl logs <id> on the etcd / kube-apiserver pods."
    fi
    warn "kind cluster creation failed (attempt 1 of 2); retrying on a warm cache..."
  done
else
  log "Kind cluster '${KIND_CLUSTER_NAME}' already exists — keeping it (RECREATE_CLUSTER=1 to rebuild)."
fi

# Podman does not honor --restart across podman-machine restarts, so after a
# reboot (or any machine stop/start) the kind node and registry containers sit
# stopped even though everything on their disks survived. Start them again.
restart_if_stopped() {
  if [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" != "true" ] \
     && docker inspect "$1" >/dev/null 2>&1; then
    log "Starting stopped container ${1} (normal after a reboot)..."
    docker start "$1"
    return 0
  fi
  # Same check in the other podman view (see cluster_exists above).
  if [ "$(env -u DOCKER_HOST docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" != "true" ] \
     && env -u DOCKER_HOST docker inspect "$1" >/dev/null 2>&1; then
    log "Starting stopped container ${1} (normal after a reboot)..."
    env -u DOCKER_HOST docker start "$1"
  fi
}
restart_if_stopped kind-registry
kind_node_names() {
  docker ps -a --filter label=io.x-k8s.kind.cluster="${KIND_CLUSTER_NAME}" --format '{{.Names}}' 2>/dev/null || true
  env -u DOCKER_HOST docker ps -a --filter label=io.x-k8s.kind.cluster="${KIND_CLUSTER_NAME}" --format '{{.Names}}' 2>/dev/null || true
}
for c in $(kind_node_names | sort -u); do
  restart_if_stopped "${c}"
done

# The node may need a minute to bring its API server back up.
if ! kubectl get --raw /readyz >/dev/null 2>&1; then
  log "Waiting for the Kubernetes API to come back..."
  ok=0
  for _ in $(seq 1 60); do
    if kubectl get --raw /readyz >/dev/null 2>&1; then ok=1; break; fi
    sleep 2
  done
  [ "${ok}" = "1" ] || die "the kind API server did not come back within 120s."
fi

if [ "$(kubectl config current-context)" != "${KUBECTL_CONTEXT}" ]; then
  log "Switching kubectl context to ${KUBECTL_CONTEXT}..."
  kubectl config use-context "${KUBECTL_CONTEXT}"
fi

# ---------------------------------------------------------------------------
# Substrate control plane
# ---------------------------------------------------------------------------
# Deploy is skipped only when the control plane is actually healthy: a
# previous run can leave half-rolled deployments (e.g. an image that failed
# to pull) that a plain existence check would mistake for success.
substrate_healthy() {
  # Read the pods' own Ready conditions, not deployment status: right after a
  # node restart the controllers have not reconciled yet and deployment status
  # is stale (shows the pre-reboot replica counts while every pod is Unknown).
  local dep pods ready
  for dep in ate-api-server atenet-router atenet-egress atelet k8s-credential-provider; do
    pods="$(kubectl -n ate-system get pods -l "app=${dep}" --no-headers 2>/dev/null | wc -l | tr -d '[:space:]')"
    [ "${pods}" -gt 0 ] || return 1
    ready="$(kubectl -n ate-system get pods -l "app=${dep}" \
      -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
    [ "$(printf '%s' "${ready}" | tr ' ' '\n' | grep -c '^True$')" = "${pods}" ] || return 1
  done
}

# After a node restart the control-plane pods need a minute or two to come
# back; wait before declaring the install unhealthy (which redeploys).
substrate_settled() {
  for _ in $(seq 1 60); do
    substrate_healthy && return 0
    sleep 5
  done
  return 1
}

if [ "${REDEPLOY_SUBSTRATE}" = "1" ] || ! substrate_settled; then
  log "Deploying substrate (ate-system) at ${SUBSTRATE_REV}..."
  # ATE_INSTALL_KIND=true fills in the kind profile: ko pushes to
  # localhost:5001, snapshots go to the in-cluster rustfs bucket
  # (gs://ate-snapshots/). No GCS bucket or snapshot-transfer GSA on kind.
  #
  # Flags beyond the plain quickstart, per the claude-managed-agents README:
  #   - credential provider k8s.io (actors' ANTHROPIC_ENVIRONMENT_KEY is
  #     injected from the ate-ant-creds Secret by the egress gateway);
  #   - the ate-ant controller's router-client SA in the ingress allowlist
  #     (kept alongside the default atenet-client so `kubectl ate proxy`
  #     keeps working);
  #   - the PerTemplateSnapshotLocation preview gate so the ActorTemplate can
  #     carry its own snapshot prefix (gs://ate-snapshots/ate-ant/).
  (cd "${WORKTREE_DIR}" && ATE_INSTALL_KIND=true go run ./cmd/ate-setup deploy ate-system \
    --credential-provider='{"name":"k8s.io"}' \
    --ingress-allowed-spiffe-ids="${INGRESS_ALLOWED_SPIFFE_IDS}" \
    --preview=PerTemplateSnapshotLocation)
else
  log "Substrate already installed — skipping deploy (REDEPLOY_SUBSTRATE=1 to redeploy)."
fi

# ---------------------------------------------------------------------------
# kubectl-ate (always (re)installed from the pinned worktree: a kubectl-ate
# from any other substrate version can speak an API this control plane
# rejects — e.g. "unknown service ateapi.Control" — and it has no `version`
# command to check against)
# ---------------------------------------------------------------------------
log "Installing kubectl-ate from the pinned worktree..."
(cd "${WORKTREE_DIR}" && go install ./cmd/kubectl-ate)
GOBIN="$(go env GOPATH)/bin"
command -v kubectl-ate >/dev/null 2>&1 || \
  warn "kubectl-ate installed to ${GOBIN} which is not on your PATH. Add it: export PATH=\"\$PATH:${GOBIN}\""

# ---------------------------------------------------------------------------
# Wait for the pieces the demo depends on
# ---------------------------------------------------------------------------
log "Waiting for ate-system to settle..."
for dep in ate-api-server atenet-router k8s-credential-provider; do
  kubectl -n ate-system rollout status "deployment/${dep}" --timeout=300s
done
kubectl -n ate-system get pods

# ---------------------------------------------------------------------------
# Smoke test: counter demo through the router (proves snapshots on kind)
# ---------------------------------------------------------------------------
if [ "${RUN_SMOKE}" = "1" ]; then
  log "Deploying the counter demo (snapshot storage smoke test)..."
  if ! kubectl get ns ate-demo-counter >/dev/null 2>&1; then
    (cd "${WORKTREE_DIR}" && ATE_INSTALL_KIND=true go run ./cmd/ate-setup deploy demo counter)
  else
    echo "    Counter demo already deployed — reusing it."
  fi

  log "Creating smoke actor and driving two requests through the router..."
  if out=$(kubectl ate create actor smoke-counter-1 -a ate-demo-counter --template counter 2>&1); then
    echo "${out}"
  else
    echo "${out}" | grep -qi "already exists" \
      || die "creating the smoke actor failed: ${out}"
    echo "    (actor already exists — reusing it)"
  fi

  # Proxy in the background; the first successful POST is also the readiness
  # probe. The actor wakes (resume from snapshot if suspended), counts, and
  # the second POST must observe a different value.
  proxy_log="$(mktemp)"
  kubectl ate proxy actor smoke-counter-1 -a ate-demo-counter "${SMOKE_PORT}:80" >"${proxy_log}" 2>&1 &
  PROXY_PID=$!
  cleanup_proxy() {
    kill "${PROXY_PID}" 2>/dev/null || true
    wait "${PROXY_PID}" 2>/dev/null || true
    rm -f "${proxy_log}"
  }
  trap cleanup_proxy EXIT

  r1=""
  for _ in $(seq 1 60); do
    if r1="$(curl -s -X POST "http://localhost:${SMOKE_PORT}/" 2>/dev/null)" && [ -n "${r1}" ]; then
      break
    fi
    sleep 1
  done
  [ -n "${r1}" ] || { cat "${proxy_log}" >&2; die "smoke actor did not answer on port ${SMOKE_PORT} within 60s."; }
  r2="$(curl -s -X POST "http://localhost:${SMOKE_PORT}/")"

  echo "    POST #1 -> ${r1}"
  echo "    POST #2 -> ${r2}"
  [ "${r1}" != "${r2}" ] || die "counter did not increment — snapshot/resume path is not healthy."
  echo "    Counter increments across requests: router + rustfs snapshots work on kind."

  cleanup_proxy
  trap - EXIT
  kubectl ate suspend actor smoke-counter-1 -a ate-demo-counter >/dev/null 2>&1 || true
fi

log "Kind install complete."
cat <<EOF

What is running:
  - kind cluster '${KIND_CLUSTER_NAME}' with substrate ${SUBSTRATE_REV} in ate-system
  - snapshots in the in-cluster rustfs bucket gs://ate-snapshots/
  - the counter demo in ate-demo-counter (smoke evidence)

Next step, once you have Anthropic managed-agents credentials:
  ./deploy-ate-ant.sh

Teardown:
  ./teardown.sh                (demo resources only)
  FULL_TEARDOWN=1 ./teardown.sh (also substrate + the kind cluster)
EOF
