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
if [ "$(docker inspect -f '{{.State.Running}}' kind-registry 2>/dev/null || true)" != "true" ] \
   || ! docker port kind-registry 2>/dev/null | grep -q ":${reg_port}"; then
  log "Starting the local registry on 127.0.0.1:${reg_port}..."
  docker rm -f kind-registry >/dev/null 2>&1 || true
  docker run -d --restart=always --label created-by=agent-substrate \
    -p "127.0.0.1:${reg_port}:5000" --network bridge --name kind-registry registry:3
else
  echo "    Local registry already running on 127.0.0.1:${reg_port}."
fi

# ---------------------------------------------------------------------------
# Kind cluster + local registry
# ---------------------------------------------------------------------------
cluster_exists() {
  (cd "${WORKTREE_DIR}" && ./hack/kind.sh get clusters 2>/dev/null | grep -qx "${KIND_CLUSTER_NAME}")
}

if [ "${RECREATE_CLUSTER}" = "1" ] || ! cluster_exists; then
  log "Creating kind cluster '${KIND_CLUSTER_NAME}' (registry already up)..."
  # This DELETES any existing cluster of the same name first.
  # (cd: create-kind-cluster.sh is path-based, but keep a uniform cwd anyway.)
  #
  # The cluster is created without the host's HTTP proxy env: kind propagates
  # it into the node containers, where a host-loopback proxy is unreachable
  # and breaks every kubelet image pull (nodes egress directly). Set
  # KEEP_PROXY_FOR_KIND=1 if your nodes really must go through a proxy.
  if [ "${KEEP_PROXY_FOR_KIND:-0}" = "1" ]; then
    (cd "${WORKTREE_DIR}" && ./hack/create-kind-cluster.sh)
  else
    (cd "${WORKTREE_DIR}" && env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
      ./hack/create-kind-cluster.sh)
  fi
else
  log "Kind cluster '${KIND_CLUSTER_NAME}' already exists — keeping it (RECREATE_CLUSTER=1 to rebuild)."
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
  local dep status avail total
  for dep in ate-api-server atenet-router k8s-credential-provider; do
    status="$(kubectl -n ate-system get deploy "${dep}" \
      -o jsonpath='{.status.availableReplicas} {.status.replicas}' 2>/dev/null || true)"
    avail="${status% *}"; avail="${avail:-0}"
    total="${status#* }"; total="${total:-0}"
    [ "${avail}" = "${total}" ] && [ "${total}" != "0" ] || return 1
  done
}

if [ "${REDEPLOY_SUBSTRATE}" = "1" ] || ! substrate_healthy; then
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
