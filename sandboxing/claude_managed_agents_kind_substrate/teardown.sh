#!/usr/bin/env bash
# Tear down the claude_managed_agents_kind_substrate demo.
#
# Default mode: removes only what deploy-ate-ant.sh created (ActorTemplate,
# atespace, the ate-ant namespace). Substrate, the counter demo and the kind
# cluster are left alone — they may be shared with other demos.
#
# FULL_TEARDOWN=1: additionally deletes the counter demo, substrate's
# ate-system namespace, and the kind cluster + local registry.
#
# REMOVE_WORKTREE=1 (with FULL_TEARDOWN=1): also removes the pinned substrate
# worktree under ~/.cache.

set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
[ -f "${DEMO_DIR}/env.sh" ] && source "${DEMO_DIR}/env.sh"

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-kind}"
SUBSTRATE_REPO="${SUBSTRATE_REPO:-${DEMO_DIR}/../../../agent-substrate/substrate}"
WORKTREE_DIR="${WORKTREE_DIR:-$HOME/.cache/kagenti-demos/claude-managed-agents-kind/substrate}"
NAMESPACE="ate-ant"
TEMPLATE="ate-ant-actor-template"
FULL_TEARDOWN="${FULL_TEARDOWN:-0}"
REMOVE_WORKTREE="${REMOVE_WORKTREE:-0}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"

log() { printf '\n==> %s\n' "$*"; }

# Podman shim on macOS: kind needs the Docker API socket via DOCKER_HOST
# (mirrors setup.sh).
if [ -z "${DOCKER_HOST:-}" ] && [ ! -S /var/run/docker.sock ] && command -v podman >/dev/null 2>&1; then
  for m in $(podman machine list --format '{{.Name}}' 2>/dev/null); do
    sock="$(podman machine inspect "${m}" --format '{{.ConnectionInfo.PodmanSocket.Path}}' 2>/dev/null || true)"
    if [ -n "${sock}" ] && [ -S "${sock}" ]; then
      export DOCKER_HOST="unix://${sock}"
      break
    fi
  done
fi

# Proxy hygiene (mirrors setup.sh): kubectl reaches the kind API server on
# loopback; keep that (and the local registry) out of any configured proxy.
if [ -n "${HTTP_PROXY:-}${HTTPS_PROXY:-}${http_proxy:-}${https_proxy:-}" ]; then
  for v in NO_PROXY no_proxy; do
    case ";${!v:-};" in
      *";kind-registry;"*) ;;
      *) export "$v"="${!v:+${!v},}kind-registry,localhost,127.0.0.1" ;;
    esac
  done
fi

if [ "$(kubectl config current-context 2>/dev/null || true)" != "${KUBECTL_CONTEXT}" ]; then
  echo "kubectl context is not ${KUBECTL_CONTEXT} — nothing to do."
  exit 0
fi

log "Deleting ActorTemplate ${NAMESPACE}/${TEMPLATE} (also drops its golden snapshot)..."
if kubectl ate get actor-template "${TEMPLATE}" -a "${NAMESPACE}" >/dev/null 2>&1; then
  kubectl ate delete actor-template "${TEMPLATE}" -a "${NAMESPACE}"
else
  echo "    (not found — skipping)"
fi

log "Deleting atespace ${NAMESPACE}..."
kubectl ate delete atespace "${NAMESPACE}" >/dev/null 2>&1 || echo "    (not found — skipping)"

log "Deleting namespace ${NAMESPACE} (controller, Valkey, WorkerPool, Secret)..."
kubectl delete namespace "${NAMESPACE}" --ignore-not-found --wait=false

if [ "${FULL_TEARDOWN}" = "1" ]; then
  if [ -e "${WORKTREE_DIR}/.git" ] || [ -d "${WORKTREE_DIR}/hack" ]; then
    log "FULL_TEARDOWN=1: deleting the counter demo..."
    (cd "${WORKTREE_DIR}" && ATE_INSTALL_KIND=true go run ./cmd/ate-setup delete demo counter) \
      >/dev/null 2>&1 || echo "    (counter demo not present — skipping)"

    log "FULL_TEARDOWN=1: deleting the kind cluster '${KIND_CLUSTER_NAME}' + local registry..."
    (cd "${WORKTREE_DIR}" && ./hack/delete-kind-cluster.sh)

    if [ "${REMOVE_WORKTREE}" = "1" ] && [ "${WORKTREE_DIR}" != "${SUBSTRATE_REPO}" ]; then
      log "REMOVE_WORKTREE=1: removing the pinned worktree ${WORKTREE_DIR}..."
      git -C "${SUBSTRATE_REPO}" worktree remove --force "${WORKTREE_DIR}" || rm -rf "${WORKTREE_DIR}"
    fi
  else
    echo "    Pinned worktree not found at ${WORKTREE_DIR} — skipping cluster deletion."
    echo "    Delete the cluster manually: kind delete cluster --name ${KIND_CLUSTER_NAME}"
  fi
  echo ""
  echo "Full teardown complete (kind cluster and registry are gone)."
else
  echo ""
  echo "Teardown complete (demo resources only)."
  echo ""
  echo "Not removed (may be shared with other demos):"
  echo "  - substrate in ate-system"
  echo "  - the counter demo in ate-demo-counter"
  echo "  - the kind cluster '${KIND_CLUSTER_NAME}' and its local registry"
  echo ""
  echo "For a full teardown: FULL_TEARDOWN=1 ./teardown.sh"
fi
