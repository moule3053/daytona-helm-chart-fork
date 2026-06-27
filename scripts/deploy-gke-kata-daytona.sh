#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART_DIR="${CHART_DIR:-${ROOT_DIR}/charts/daytona}"
CERT_MANAGER_MANIFEST="${CERT_MANAGER_MANIFEST:-${CHART_DIR}/cert-manager-daytona.yaml}"

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
ZONE="${ZONE:-us-central1-a}"
CLUSTER_NAME="${CLUSTER_NAME:-daytona}"
KATA_NODE_POOL="${KATA_NODE_POOL:-daytona-kata}"
BASE_DOMAIN="${BASE_DOMAIN:-daytona.aimodelscompass.com}"
KATA_VERSION="${KATA_VERSION:-3.2.0}"
RUNTIME_CLASS_NAME="${RUNTIME_CLASS_NAME:-kata-qemu}"

SYSTEM_MACHINE_TYPE="${SYSTEM_MACHINE_TYPE:-n2-standard-4}"
SYSTEM_DISK_SIZE="${SYSTEM_DISK_SIZE:-150}"
KATA_MACHINE_TYPE="${KATA_MACHINE_TYPE:-n2-standard-8}"
KATA_DISK_SIZE="${KATA_DISK_SIZE:-500}"
KATA_MIN_NODES="${KATA_MIN_NODES:-1}"
KATA_MAX_NODES="${KATA_MAX_NODES:-10}"

log() {
  printf '\n[%s] %s\n' "$(date +'%Y-%m-%dT%H:%M:%S%z')" "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

wait_for_cluster_running() {
  log "Waiting for GKE cluster ${CLUSTER_NAME} to be RUNNING"
  local status=""
  for _ in $(seq 1 120); do
    status="$(gcloud container clusters describe "${CLUSTER_NAME}" \
      --project "${PROJECT_ID}" \
      --zone "${ZONE}" \
      --format='value(status)' 2>/dev/null || true)"
    if [[ "${status}" == "RUNNING" ]]; then
      log "Cluster ${CLUSTER_NAME} is RUNNING"
      return 0
    fi
    printf '  cluster status: %s\n' "${status:-not found}"
    sleep 15
  done
  die "Cluster ${CLUSTER_NAME} did not become RUNNING"
}

wait_for_node_pool_running() {
  local pool="$1"
  log "Waiting for node pool ${pool} to be RUNNING"
  local status=""
  for _ in $(seq 1 120); do
    status="$(gcloud container node-pools describe "${pool}" \
      --project "${PROJECT_ID}" \
      --cluster "${CLUSTER_NAME}" \
      --zone "${ZONE}" \
      --format='value(status)' 2>/dev/null || true)"
    if [[ "${status}" == "RUNNING" ]]; then
      log "Node pool ${pool} is RUNNING"
      return 0
    fi
    printf '  node pool %s status: %s\n' "${pool}" "${status:-not found}"
    sleep 15
  done
  die "Node pool ${pool} did not become RUNNING"
}

cluster_exists() {
  gcloud container clusters describe "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}" >/dev/null 2>&1
}

node_pool_exists() {
  local pool="$1"
  gcloud container node-pools describe "${pool}" \
    --project "${PROJECT_ID}" \
    --cluster "${CLUSTER_NAME}" \
    --zone "${ZONE}" >/dev/null 2>&1
}

main() {
  require_cmd gcloud
  require_cmd kubectl
  require_cmd helm
  require_cmd curl

  [[ -n "${PROJECT_ID}" ]] || die "PROJECT_ID is not set and no gcloud default project is configured"
  [[ -n "${CLOUDFLARE_API_KEY:-}" ]] || die "CLOUDFLARE_API_KEY must be set"
  [[ -d "${CHART_DIR}" ]] || die "Chart directory not found: ${CHART_DIR}"
  [[ -f "${CERT_MANAGER_MANIFEST}" ]] || die "cert-manager manifest not found: ${CERT_MANAGER_MANIFEST}"

  log "Using project=${PROJECT_ID} zone=${ZONE} cluster=${CLUSTER_NAME} baseDomain=${BASE_DOMAIN}"
  gcloud config set project "${PROJECT_ID}"
  gcloud services enable container.googleapis.com --project "${PROJECT_ID}"

  if cluster_exists; then
    log "Cluster ${CLUSTER_NAME} already exists"
  else
    log "Creating GKE cluster ${CLUSTER_NAME} with the normal system node pool"
    gcloud container clusters create "${CLUSTER_NAME}" \
      --project "${PROJECT_ID}" \
      --zone "${ZONE}" \
      --release-channel regular \
      --num-nodes 1 \
      --machine-type "${SYSTEM_MACHINE_TYPE}" \
      --disk-type pd-balanced \
      --disk-size "${SYSTEM_DISK_SIZE}" \
      --image-type UBUNTU_CONTAINERD \
      --enable-ip-alias \
      --workload-pool "${PROJECT_ID}.svc.id.goog" \
      --node-labels daytona-role=system
  fi
  wait_for_cluster_running

  log "Fetching cluster credentials"
  gcloud container clusters get-credentials "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}"

  if node_pool_exists "${KATA_NODE_POOL}"; then
    log "Node pool ${KATA_NODE_POOL} already exists"
  else
    log "Creating Kata runner node pool ${KATA_NODE_POOL}"
    gcloud container node-pools create "${KATA_NODE_POOL}" \
      --project "${PROJECT_ID}" \
      --cluster "${CLUSTER_NAME}" \
      --zone "${ZONE}" \
      --machine-type "${KATA_MACHINE_TYPE}" \
      --disk-type pd-balanced \
      --disk-size "${KATA_DISK_SIZE}" \
      --image-type UBUNTU_CONTAINERD \
      --enable-nested-virtualization \
      --num-nodes "${KATA_MIN_NODES}" \
      --enable-autoscaling \
      --min-nodes "${KATA_MIN_NODES}" \
      --max-nodes "${KATA_MAX_NODES}" \
      --node-labels daytona-sandbox-c=true,daytona-role=sandbox,nested-virtualization=enabled,kata-containers=true \
      --node-taints sandbox=true:NoSchedule
  fi
  wait_for_node_pool_running "${KATA_NODE_POOL}"

  log "Waiting for Kubernetes nodes to be Ready"
  kubectl wait --for=condition=Ready node --all --timeout=10m
  kubectl get nodes -L daytona-role,daytona-sandbox-c,nested-virtualization,kata-containers

  log "Installing Kata on the sandbox node pool"
  kubectl apply -f "https://raw.githubusercontent.com/kata-containers/kata-containers/${KATA_VERSION}/tools/packaging/kata-deploy/kata-rbac/base/kata-rbac.yaml"
  curl -fsSLo /tmp/kata-deploy.yaml \
    "https://raw.githubusercontent.com/kata-containers/kata-containers/${KATA_VERSION}/tools/packaging/kata-deploy/kata-deploy/base/kata-deploy.yaml"
  kubectl patch --local -f /tmp/kata-deploy.yaml \
    --type merge \
    -p '{
      "spec": {
        "template": {
          "spec": {
            "nodeSelector": {
              "kata-containers": "true",
              "daytona-sandbox-c": "true"
            },
            "tolerations": [
              {
                "key": "sandbox",
                "operator": "Equal",
                "value": "true",
                "effect": "NoSchedule"
              }
            ]
          }
        }
      }
    }' \
    -o yaml | kubectl apply -f -
  kubectl rollout status daemonset/kata-deploy -n kube-system --timeout=10m

  log "Creating RuntimeClass ${RUNTIME_CLASS_NAME}"
  kubectl apply -f - <<EOF
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: ${RUNTIME_CLASS_NAME}
handler: kata-qemu
scheduling:
  nodeSelector:
    kata-containers: "true"
    daytona-sandbox-c: "true"
  tolerations:
    - key: "sandbox"
      operator: "Equal"
      value: "true"
      effect: "NoSchedule"
EOF

  log "Running Kata smoke test"
  kubectl delete pod kata-smoke --ignore-not-found=true
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: kata-smoke
spec:
  runtimeClassName: ${RUNTIME_CLASS_NAME}
  restartPolicy: Never
  containers:
    - name: busybox
      image: busybox:1.36
      command: ["sh", "-c", "uname -r && sleep 30"]
EOF
  kubectl wait --for=condition=Ready pod/kata-smoke --timeout=5m
  kubectl logs kata-smoke
  kubectl delete pod kata-smoke --ignore-not-found=true

  log "Installing ingress-nginx"
  helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null
  helm repo update ingress-nginx
  kubectl create namespace ingress-nginx --dry-run=client -o yaml | kubectl apply -f -
  helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
    --namespace ingress-nginx \
    --wait \
    --timeout 10m

  log "Installing cert-manager"
  helm repo add jetstack https://charts.jetstack.io >/dev/null
  helm repo update jetstack
  kubectl create namespace cert-manager --dry-run=client -o yaml | kubectl apply -f -
  helm upgrade --install cert-manager jetstack/cert-manager \
    --namespace cert-manager \
    --set crds.enabled=true \
    --wait \
    --timeout 10m

  log "Creating Cloudflare API token secret"
  kubectl create secret generic cloudflare-api-token-secret \
    -n cert-manager \
    --from-literal=api-token="${CLOUDFLARE_API_KEY}" \
    --dry-run=client -o yaml | kubectl apply -f -

  log "Preparing Daytona namespace and TLS resources"
  kubectl create namespace daytona --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f "${CERT_MANAGER_MANIFEST}"

  log "Building chart dependencies"
  helm dependency build "${CHART_DIR}"

  log "Deploying Daytona"
  helm upgrade --install daytona "${CHART_DIR}" \
    --namespace daytona \
    --set "baseDomain=${BASE_DOMAIN}" \
    --wait \
    --timeout 20m

  log "Final status"
  kubectl get nodes -L daytona-role,daytona-sandbox-c,nested-virtualization,kata-containers
  kubectl get runtimeclass "${RUNTIME_CLASS_NAME}" -o yaml
  kubectl get pods -n daytona -o wide
  kubectl get certificate -n daytona
  kubectl get svc -n ingress-nginx ingress-nginx-controller -o wide
  kubectl get svc -n daytona daytona-ssh-gateway -o wide

  log "Deployment script completed"
}

main "$@"
