#!/usr/bin/env bash
# Deploy claude-managed-agents (ate-ant) onto the kind substrate install made
# by setup.sh. This is the Anthropic-credential-dependent half of the demo.
#
#   1. Publishes the substrate gVisor worker image (ateworker-gvisor) from the
#      pinned worktree into the kind local registry (localhost:5001).
#   2. Builds the ate-ant image from your claude-managed-agents clone and
#      pushes it to the same registry.
#   3. Applies the ate-ant manifests (namespace, Secret, Valkey, WorkerPool,
#      controller Deployment), restarts the credential provider, creates the
#      atespace + access policy, and registers the ActorTemplate with its
#      snapshot prefix in the in-cluster rustfs bucket.
#
# Requires ANTHROPIC_API_KEY, ANTHROPIC_ENVIRONMENT_ID and
# ANTHROPIC_ENVIRONMENT_KEY (see env.sh.example).

set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
[ -f "${DEMO_DIR}/env.sh" ] && source "${DEMO_DIR}/env.sh"

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-kind}"
SUBSTRATE_REPO="${SUBSTRATE_REPO:-${DEMO_DIR}/../../../agent-substrate/substrate}"
ATE_ANT_REPO="${ATE_ANT_REPO:-${DEMO_DIR}/../../../agent-substrate/claude-managed-agents}"
SUBSTRATE_UPSTREAM="${SUBSTRATE_UPSTREAM:-https://github.com/agent-substrate/substrate.git}"
WORKTREE_DIR="${WORKTREE_DIR:-$HOME/.cache/kagenti-demos/claude-managed-agents-kind/substrate}"
REGISTRY="${KIND_REGISTRY_PORT:-5001}"
REGISTRY_HOST="localhost:${REGISTRY}"
REPLICAS="${REPLICAS:-1}"
SNAPSHOTS_BUCKET="${SNAPSHOTS_BUCKET:-gs://ate-snapshots/ate-ant/}"
NAMESPACE="ate-ant"
TEMPLATE="ate-ant-actor-template"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"

log()  { printf '\n==> %s\n' "$*"; }
die()  { printf '    ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }

# Proxy hygiene (mirrors setup.sh): keep loopback and the local registry out
# of any configured HTTP proxy so image pushes/pulls and kubectl don't detour
# through it.
if [ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}${http_proxy:-}${https_proxy:-}" ]; then
  for v in NO_PROXY no_proxy; do
    case ";${!v:-};" in
      *";kind-registry;"*) ;;
      *) export "$v"="${!v:+${!v},}kind-registry,localhost,127.0.0.1" ;;
    esac
  done
fi

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
log "Preflight..."
[ "$(kubectl config current-context)" = "${KUBECTL_CONTEXT}" ] \
  || die "kubectl context is not ${KUBECTL_CONTEXT}. Run setup.sh first."
kubectl -n ate-system get deploy ate-api-server >/dev/null 2>&1 \
  || die "substrate is not installed in ate-system. Run setup.sh first."
command -v kubectl-ate >/dev/null 2>&1 || die "kubectl-ate not found. Run setup.sh first."
[ -d "${ATE_ANT_REPO}/.git" ] || die "ATE_ANT_REPO '${ATE_ANT_REPO}' is not a git clone."

for var in ANTHROPIC_API_KEY ANTHROPIC_ENVIRONMENT_ID ANTHROPIC_ENVIRONMENT_KEY; do
  [ -n "${!var:-}" ] || die "${var} is not set (see env.sh.example)."
done

# Container engine. Note: when `docker` is the podman shim (macOS), its
# `push` still tries HTTPS against the plain-HTTP local registry, so pushes
# go through `podman push --tls-verify=false` instead (see step 2 below).
IS_PODMAN_SHIM=0
if docker version 2>/dev/null | grep "Podman Engine" >/dev/null; then
  IS_PODMAN_SHIM=1
fi
CONTAINER_ENGINE="${CONTAINER_ENGINE:-}"
if [ -z "${CONTAINER_ENGINE}" ]; then
  if command -v docker >/dev/null 2>&1; then CONTAINER_ENGINE=docker
  elif command -v podman >/dev/null 2>&1; then CONTAINER_ENGINE=podman
  else die "neither docker nor podman found."; fi
fi
engine_run() {
  if [ "${CONTAINER_ENGINE}" = "podman" ]; then
    podman "$@" --tls-verify=false
  else
    docker "$@"
  fi
}

# Match the image platform to the kind node architecture (Apple Silicon kind
# nodes are arm64; the upstream Makefile hardcodes linux/amd64 for GKE).
case "$(uname -m)" in
  arm64|aarch64) PLATFORM="linux/arm64" ;;
  *)             PLATFORM="linux/amd64" ;;
esac
echo "    engine=${CONTAINER_ENGINE} platform=${PLATFORM} registry=${REGISTRY_HOST}"

# Resolve the pinned worktree (same logic as setup.sh).
if [ -z "${SUBSTRATE_REV:-}" ]; then
  SUBSTRATE_REV="$(cd "${ATE_ANT_REPO}" && go list -m -f '{{.Version}}' go.ate.dev/substrate)"
fi
if [ "${SUBSTRATE_REV}" = "HEAD" ]; then
  WORKTREE_DIR="${SUBSTRATE_REPO}"
elif [ ! -e "${WORKTREE_DIR}/.git" ]; then
  die "pinned worktree ${WORKTREE_DIR} not found. Run setup.sh first (it creates it)."
fi
echo "    substrate worktree: ${WORKTREE_DIR} (${SUBSTRATE_REV})"

# ---------------------------------------------------------------------------
# 1. gVisor worker image (ateworker-gvisor) -> local registry
# ---------------------------------------------------------------------------
# Digest-pinned output line looks like:
#   ateworker-gvisor: localhost:5001/ateworker-gvisor@sha256:...
if [ -z "${ATEOM_IMAGE:-}" ]; then
  log "Building + publishing substrate worker images (ko) to ${REGISTRY_HOST}..."
  publish_out="$(cd "${WORKTREE_DIR}" && \
    go run ./cmd/ate-setup publish worker-images --no-dev-env \
      --ko-docker-repo="${REGISTRY_HOST}")"
  echo "${publish_out}"
  ATEOM_IMAGE="$(echo "${publish_out}" | grep '^ateworker-gvisor:' | awk '{print $2}')"
  [ -n "${ATEOM_IMAGE}" ] || die "could not parse the ateworker-gvisor reference from ate-setup output."
fi
echo "    ATEOM_IMAGE=${ATEOM_IMAGE}"

# ---------------------------------------------------------------------------
# 2. ate-ant image -> local registry
# ---------------------------------------------------------------------------
if [ -z "${WORKER_IMAGE:-}" ]; then
  log "Building the ate-ant image (${PLATFORM}) and pushing to ${REGISTRY_HOST}..."
  (cd "${ATE_ANT_REPO}" && engine_run build --platform "${PLATFORM}" \
    -t "${REGISTRY_HOST}/ate-ant:latest" .)
  if [ "${IS_PODMAN_SHIM}" = "1" ] || [ "${CONTAINER_ENGINE}" = "podman" ]; then
    # The podman shim's push tries HTTPS against the plain-HTTP local
    # registry ("server gave HTTP response to HTTPS client").
    if command -v podman >/dev/null 2>&1; then
      podman push --tls-verify=false "${REGISTRY_HOST}/ate-ant:latest"
    else
      die "CONTAINER_ENGINE=${CONTAINER_ENGINE} but podman not found for the insecure push."
    fi
  else
    engine_run push "${REGISTRY_HOST}/ate-ant:latest"
  fi
  # Prefer a digest-pinned reference (what the manifests are designed for).
  # Ask the registry itself for the tag's digest: podman's image-inspect
  # RepoDigests can disagree with what the registry stored (see
  # bin/podman-compat/docker), and the kubelet pulls by the registry's digest.
  digest="$(curl -sI \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "http://${REGISTRY_HOST}/v2/ate-ant/manifests/latest" \
    | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}')"
  if [ -n "${digest}" ]; then
    WORKER_IMAGE="${REGISTRY_HOST}/ate-ant@${digest}"
  else
    warn "could not read the pushed digest from the registry; falling back to the tag"
    WORKER_IMAGE="${REGISTRY_HOST}/ate-ant:latest"
  fi
fi
echo "    WORKER_IMAGE=${WORKER_IMAGE}"

# ---------------------------------------------------------------------------
# 3. Kubernetes manifests
# ---------------------------------------------------------------------------
log "Applying ate-ant manifests (replicas=${REPLICAS})..."
# The manifest command reads ANTHROPIC_* from the environment and embeds the
# environment id/key in the ate-ant-creds Secret (the actors themselves only
# ever see a placeholder; the egress gateway injects the real key).
(cd "${ATE_ANT_REPO}" && go run ./cmd/ate-ant manifest \
  --worker-image "${WORKER_IMAGE}" \
  --ateom-image  "${ATEOM_IMAGE}" \
  --replicas     "${REPLICAS}") | kubectl apply -f -

# The credential provider reads its namespace policy at startup; the manifests
# above just granted the ate-ant atespace access to the ate-ant-creds Secret.
log "Restarting the credential provider to pick up the new policy..."
kubectl -n ate-system rollout restart deployment/k8s-credential-provider
kubectl -n ate-system rollout status deployment/k8s-credential-provider --timeout=180s

# ---------------------------------------------------------------------------
# 4. Atespace + access policy
# ---------------------------------------------------------------------------
log "Creating atespace ${NAMESPACE}..."
if out=$(kubectl ate create atespace "${NAMESPACE}" 2>&1); then
  echo "${out}"
else
  echo "${out}" | grep -qi "already exists" || die "creating atespace failed: ${out}"
  echo "    (atespace already exists — reusing it)"
fi

log "Granting the controller's router-client SA the editor role..."
# The controller (system:serviceaccount:ate-ant:router-client) creates,
# resumes and suspends actors through the substrate API. Tolerate re-runs:
# an already-present policy means a previous deploy already granted it.
if out=$(kubectl ate create access-policy -a "${NAMESPACE}" -f - <<EOF 2>&1
bindings:
- role: editor
  members:
  - user:system:serviceaccount:${NAMESPACE}:router-client
EOF
); then
  echo "${out}"
else
  if kubectl ate get access-policy -a "${NAMESPACE}" >/dev/null 2>&1; then
    echo "    (access policy already exists — reusing it)"
  else
    die "creating the access policy failed: ${out}"
  fi
fi

# ---------------------------------------------------------------------------
# 5. ActorTemplate (snapshot prefix in the rustfs bucket)
# ---------------------------------------------------------------------------
log "Registering ActorTemplate ${NAMESPACE}/${TEMPLATE} (snapshots: ${SNAPSHOTS_BUCKET})..."
# ActorTemplates are immutable and live in the substrate control plane, not in
# Kubernetes. --preview is required server-side because the install enabled
# the PerTemplateSnapshotLocation gate and the template carries its own
# snapshotConfig.storageLocation.
if kubectl ate get actor-template "${TEMPLATE}" -a "${NAMESPACE}" >/dev/null 2>&1; then
  die "template ${NAMESPACE}/${TEMPLATE} already exists and is immutable; delete it first:
    kubectl ate delete actor-template ${TEMPLATE} -a ${NAMESPACE}"
fi
(cd "${ATE_ANT_REPO}" && go run ./cmd/ate-ant manifest template \
  --worker-image     "${WORKER_IMAGE}" \
  --snapshots-bucket "${SNAPSHOTS_BUCKET}") | kubectl ate create actor-template --preview -f -

# ---------------------------------------------------------------------------
# 6. Wait for the daemon + pre-warmed workers
# ---------------------------------------------------------------------------
log "Waiting for the ate-ant controller..."
kubectl -n "${NAMESPACE}" rollout status deployment/ate-ant-controller --timeout=300s
log "Waiting for the worker pool (${REPLICAS} pre-warmed gVisor workers)..."
# Wait on the WorkerPool's own status; `kubectl wait pod` races with scale events.
ready=0
for _ in $(seq 1 90); do
  status="$(kubectl -n "${NAMESPACE}" get workerpool ate-ant-workerpool \
    -o jsonpath='{.status.readyReplicas} {.status.replicas}' 2>/dev/null || true)"
  ready="${status% *}"; ready="${ready:-0}"
  if [ "${ready}" = "${REPLICAS}" ] && [ "${REPLICAS}" != "0" ]; then
    echo "    ${ready}/${REPLICAS} ready"
    break
  fi
  sleep 2
done
[ "${ready}" = "${REPLICAS}" ] || die "workerpool did not reach ${REPLICAS} ready replicas within 180s (got ${ready}). Check: kubectl -n ${NAMESPACE} describe workerpool ate-ant-workerpool"

kubectl -n "${NAMESPACE}" get pods

log "ate-ant is deployed."
cat <<EOF

Run an agent (tool calls execute inside gVisor actors on kind):

  cd ${ATE_ANT_REPO}
  go run ./examples/agent --prompt "Run 'uname -a' in bash and show the output."

Watch it work:

  kubectl get pods -n ${NAMESPACE}
  kubectl logs -n ${NAMESPACE} -l app=ate-ant-controller -f
  kubectl ate get actors -a ${NAMESPACE}

Teardown: ./teardown.sh (FULL_TEARDOWN=1 also removes substrate + the cluster)
EOF
