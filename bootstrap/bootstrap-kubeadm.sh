#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ARGOCD_VERSION="${ARGOCD_VERSION:-v2.14.20}"
EXPECTED_API_HOST="k8s-api.lab.internal"

SINGLE_NODE=false
FORCE=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [--single-node] [--force] [-h|--help]

Day-0 bootstrap for the kubeadm cluster:
  1. Render and apply Cilium via Kustomize + Helm (Server-Side Apply)
  2. Wait for a Ready node and Cilium/CoreDNS rollouts
  3. Optionally untaint the control-plane node (--single-node)
  4. Label node melany with role master (node-role.kubernetes.io/master)
  5. Install Argo CD (${ARGOCD_VERSION}) with Server-Side Apply
  6. Apply bootstrap/base with Server-Side Apply

Options:
  --single-node   Remove node-role.kubernetes.io/control-plane:NoSchedule taint
  --force         Skip the API server hostname check (${EXPECTED_API_HOST})
  -h, --help      Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --single-node)
      SINGLE_NODE=true
      shift
      ;;
    --force)
      FORCE=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

for bin in kubectl helm; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    echo "ERROR: Required command '${bin}' not found in PATH." >&2
    exit 1
  fi
done

CURRENT_CONTEXT="$(kubectl config current-context 2>/dev/null || echo "<none>")"
SERVER_URL="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"

if [[ "${FORCE}" != "true" && "${SERVER_URL}" != *"${EXPECTED_API_HOST}"* ]]; then
  echo "ERROR: Current kubeconfig context '${CURRENT_CONTEXT}' points to '${SERVER_URL}'," >&2
  echo "       which does not contain '${EXPECTED_API_HOST}'. Aborting (pass --force to override)." >&2
  exit 1
fi

echo "==> Bootstrapping kubeadm cluster (context: ${CURRENT_CONTEXT}, server: ${SERVER_URL})"

K8S_SERVICE_HOST="$(awk -F: '/^k8sServiceHost:/ { gsub(/^[[:space:]"]+|[[:space:]"]+$/, "", $2); print $2; exit }' "${REPO_ROOT}/apps/cilium/base/values.yaml" || true)"
if [[ -n "${K8S_SERVICE_HOST}" ]] && ! [[ "${K8S_SERVICE_HOST}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  if command -v dig >/dev/null 2>&1; then
    dns_result="$(dig +short "${K8S_SERVICE_HOST}" 2>/dev/null || true)"
    if [[ -z "${dns_result}" && "${FORCE}" != "true" ]]; then
      echo "ERROR: DNS lookup for '${K8S_SERVICE_HOST}' (from apps/cilium/base/values.yaml) returned no records." >&2
      echo "       Cilium pods do not read the node's /etc/hosts and need either an upstream DNS A record" >&2
      echo "       pointing ${K8S_SERVICE_HOST} to 10.0.0.4 or an IP set in k8sServiceHost." >&2
      echo "       Aborting (pass --force to override)." >&2
      exit 1
    fi
  fi
fi

echo "==> Step 1: Applying Cilium from apps/cilium/overlays/prod"
kubectl kustomize --enable-helm "${REPO_ROOT}/apps/cilium/overlays/prod" \
  | kubectl apply --server-side --field-manager=argocd-controller -f -

echo "==> Step 2: Waiting for at least one Ready node (timeout: 300s)"
deadline=$((SECONDS + 300))
while true; do
  ready_count="$(kubectl get nodes -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{"\n"}{end}{end}' 2>/dev/null | grep -c '^True$' || true)"
  if [[ "${ready_count}" -ge 1 ]]; then
    echo "Found ${ready_count} Ready node(s)."
    break
  fi
  if (( SECONDS >= deadline )); then
    echo "ERROR: Timed out waiting for at least one node to reach Ready." >&2
    kubectl get nodes || true
    exit 1
  fi
  sleep 5
done

echo "==> Waiting for Cilium and CoreDNS rollouts in kube-system"
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s
# Use condition=Available instead of rollout status: CoreDNS is created by kubeadm init
# and retains Progressing=False (ProgressDeadlineExceeded) if the cluster waited >10m for CNI,
# even after all CoreDNS pods become Running and Ready.
kubectl -n kube-system wait --for=condition=Available deployment/coredns --timeout=300s

if [[ "${SINGLE_NODE}" == "true" ]]; then
  echo "==> Step 3: Removing control-plane NoSchedule taint (--single-node)"
  kubectl taint nodes --all node-role.kubernetes.io/control-plane- || true
else
  echo "==> Step 3: Skipping control-plane untaint (pass --single-node to enable)"
fi

echo "==> Step 4: Labeling node melany with node-role.kubernetes.io/master"
kubectl label node melany node-role.kubernetes.io/master="" --overwrite

echo "==> Step 5: Installing Argo CD ${ARGOCD_VERSION} into namespace argocd"
kubectl create namespace argocd --dry-run=client -o yaml \
  | kubectl apply --server-side -f -
kubectl apply --server-side -n argocd \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

echo "==> Waiting for Argo CD server and repo-server rollouts"
kubectl -n argocd rollout status deployment/argocd-server --timeout=300s
kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=300s

echo "==> Step 6: Applying bootstrap/base with Server-Side Apply"
kubectl apply --server-side --field-manager=gitops-bootstrap -k "${REPO_ROOT}/bootstrap/base"

echo "==> Restarting Argo CD repo-server and application-controller to reload argocd-cm"
kubectl -n argocd rollout restart deployment/argocd-repo-server statefulset/argocd-application-controller
kubectl -n argocd rollout status deployment/argocd-repo-server --timeout=180s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=180s

echo "==> Bootstrap complete."
