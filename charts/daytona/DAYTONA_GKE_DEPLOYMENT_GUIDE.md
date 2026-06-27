# Daytona GKE Deployment Guide

This runbook documents the steps used to create a GKE-backed Daytona deployment with ingress-nginx, Cloudflare DNS, Let's Encrypt certificates via cert-manager, and the follow-up fixes applied during validation.

## 1. Prerequisites

- `gcloud`, `kubectl`, and `helm` installed locally.
- A GCP project with GKE enabled.
- GKE Standard mode. Autopilot does not support the host-level runner setup used here.
- Nested virtualization allowed for the project or organization policy.
- A GKE zone with N2 machine availability for the Kata runner node pool.
- DNS zone `aimodelscompass.com` hosted in Cloudflare.
- A Cloudflare API token with:
  - `Zone - DNS - Edit`
  - `Zone - Zone - Read`
  - Scope limited to the `aimodelscompass.com` zone.

## 2. Create The GKE Cluster

Set common variables:

```bash
export PROJECT_ID="neurolonicweb"
export ZONE="us-central1-a"
export CLUSTER_NAME="daytona"
export KATA_VERSION="3.2.0"
export RUNTIME_CLASS_NAME="kata-qemu"

gcloud config set project "$PROJECT_ID"
gcloud services enable container.googleapis.com
```

Create the cluster with a normal system node pool. Daytona control-plane services, ingress, cert-manager, Dex, Harbor, PostgreSQL, and Redis run on these regular nodes.

```bash
gcloud container clusters create "$CLUSTER_NAME" \
    --zone "$ZONE" \
    --release-channel regular \
    --num-nodes 1 \
    --machine-type n2-standard-4 \
    --disk-type pd-balanced \
    --disk-size 150 \
    --image-type UBUNTU_CONTAINERD \
    --enable-ip-alias \
    --workload-pool "$PROJECT_ID.svc.id.goog" \
    --node-labels daytona-role=system
```

Create a separate Kata-enabled sandbox node pool for Daytona runners. This pool follows the Kata GKE sandbox pattern: Ubuntu containerd nodes, N2 machines, nested virtualization, dedicated labels, and a taint that keeps general workloads off the pool.

```bash
gcloud container node-pools create daytona-kata \
    --cluster "$CLUSTER_NAME" \
    --zone "$ZONE" \
    --machine-type n2-standard-8 \
    --disk-type pd-balanced \
    --disk-size 500 \
    --image-type UBUNTU_CONTAINERD \
    --enable-nested-virtualization \
    --num-nodes 1 \
    --enable-autoscaling \
    --min-nodes 1 \
    --max-nodes 10 \
    --node-labels daytona-sandbox-c=true,daytona-role=sandbox,nested-virtualization=enabled,kata-containers=true \
    --node-taints sandbox=true:NoSchedule
```

The Daytona runner DaemonSet uses the `daytona-sandbox-c=true` label and tolerates the `sandbox=true:NoSchedule` taint. Because only the `daytona-kata` pool has that label, runners land on the Kata node pool.

Fetch credentials:

```bash
gcloud container clusters get-credentials "$CLUSTER_NAME" \
  --zone "$ZONE" \
  --project "$PROJECT_ID"
```

Verify access:

```bash
kubectl get nodes -L daytona-role,daytona-sandbox-c,nested-virtualization,kata-containers
```

Expected shape:

```text
NAME                                      DAYTONA-ROLE   DAYTONA-SANDBOX-C   NESTED-VIRTUALIZATION   KATA-CONTAINERS
gke-daytona-default-pool-...              system
gke-daytona-daytona-kata-...              sandbox        true                enabled                 true
```

## 3. Install Kata On The Sandbox Node Pool

Install the Kata deployment RBAC:

```bash
kubectl apply -f "https://raw.githubusercontent.com/kata-containers/kata-containers/${KATA_VERSION}/tools/packaging/kata-deploy/kata-rbac/base/kata-rbac.yaml"
```

Apply `kata-deploy` only to the `daytona-kata` node pool. The upstream manifest has no node selector by default, so this local patch prevents Kata installation from running on the normal system pool.

```bash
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
```

Wait for Kata installation:

```bash
kubectl rollout status daemonset/kata-deploy \
  -n kube-system \
  --timeout=10m
```

Create a RuntimeClass for Kata workloads and constrain it to the Daytona Kata runner pool:

```bash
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
```

Verify the RuntimeClass:

```bash
kubectl get runtimeclass "$RUNTIME_CLASS_NAME" -o yaml
```

## 4. Install ingress-nginx

Install the NGINX ingress controller:

```bash
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update ingress-nginx

kubectl create namespace ingress-nginx

helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  --namespace ingress-nginx
```

Wait for the controller:

```bash
kubectl rollout status deployment/ingress-nginx-controller \
  -n ingress-nginx \
  --timeout=180s
```

Get the ingress IP:

```bash
kubectl get svc -n ingress-nginx
```

In this deployment, the ingress address became:

```text
136.111.66.66
```

## 5. Configure Cloudflare DNS

Create DNS records pointing to the ingress IP.

Required records:

```text
daytona.aimodelscompass.com        A      136.111.66.66
dex.daytona.aimodelscompass.com    A      136.111.66.66
harbor.daytona.aimodelscompass.com A      136.111.66.66
proxy.daytona.aimodelscompass.com  A      136.111.66.66
*.proxy.daytona.aimodelscompass.com A     136.111.66.66
ssh.daytona.aimodelscompass.com    A      <ssh-gateway-load-balancer-ip>
```

For cert-manager DNS-01 validation, the records can be proxied or DNS-only, but for troubleshooting keep them DNS-only until everything is issued and reachable.

## 6. Install Daytona Helm Chart

Create the namespace:

```bash
kubectl create namespace daytona
```

Install the local chart:

```bash
helm upgrade --install daytona ./charts/daytona \
  --namespace daytona \
  --set baseDomain=daytona.aimodelscompass.com
```

The deployed release used these key values:

```yaml
baseDomain: daytona.aimodelscompass.com

services:
  api:
    image:
      repository: daytonaio/daytona-api
      tag: v0.168.4-k8s-oss-amd64
    ingress:
      enabled: true
      className: nginx
      tls: true

  proxy:
    image:
      repository: daytonaio/daytona-proxy
      tag: v0.168.4-k8s-oss-amd64
    ingress:
      enabled: true
      className: nginx
      tls: true

  runner:
    image:
      repository: daytonaio/daytona-runner
      tag: v0.168.4-k8s-oss-amd64
    # Runner pods use the chart's sandbox node selector:
    # daytona-sandbox-c=true. In this guide, only the daytona-kata
    # node pool has that label, so runners schedule onto Kata nodes.

  runnermanager:
    image:
      repository: daytonaio/daytona-runner-manager
      tag: v0.168.4-k8s-oss-amd64
    env:
      REGION_ID: us
      PROVIDER_TYPE: kubernetes

dex:
  enabled: true
  ingress:
    enabled: true
    className: nginx
    tls: true

harbor:
  enabled: true
  externalURL: https://harbor.daytona.aimodelscompass.com
  expose:
    type: ingress
    ingress:
      className: nginx
      hosts:
        core: harbor.daytona.aimodelscompass.com
    tls:
      enabled: true
      certSource: secret
      secret:
        secretName: daytona.aimodelscompass.com-tls
```

Expected ingresses:

```bash
kubectl get ingress -n daytona -o wide
```

Expected hosts:

```text
daytona.aimodelscompass.com
dex.daytona.aimodelscompass.com
harbor.daytona.aimodelscompass.com
proxy.daytona.aimodelscompass.com
*.proxy.daytona.aimodelscompass.com
```

Verify the runners are on the Kata node pool:

```bash
kubectl get pods -n daytona -l app.kubernetes.io/component=runner -o wide
kubectl get nodes -L daytona-role,daytona-sandbox-c,kata-containers
```

Runner pods should be scheduled on nodes with:

```text
daytona-role=sandbox
daytona-sandbox-c=true
kata-containers=true
```

## 7. Install cert-manager

Create the namespace and install cert-manager:

```bash
kubectl create namespace cert-manager

helm repo add jetstack https://charts.jetstack.io
helm repo update jetstack

helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --set crds.enabled=true
```

Wait for all cert-manager deployments:

```bash
kubectl rollout status deployment/cert-manager -n cert-manager --timeout=180s
kubectl rollout status deployment/cert-manager-webhook -n cert-manager --timeout=180s
kubectl rollout status deployment/cert-manager-cainjector -n cert-manager --timeout=180s
```

## 8. Create Cloudflare API Token Secret

Create a Cloudflare token using the `Edit zone DNS` template and restrict it to `aimodelscompass.com`.

Store it in the `cert-manager` namespace:

```bash
kubectl create secret generic cloudflare-api-token-secret \
  -n cert-manager \
  --from-literal=api-token='<cloudflare-api-token>'
```

Verify:

```bash
kubectl get secret cloudflare-api-token-secret -n cert-manager
```

## 9. Create Let's Encrypt Issuer And Certificates

The manifest is stored in this repo:

```text
cert-manager-daytona.yaml
```

It creates:

- `ClusterIssuer/letsencrypt-cloudflare`
- `Certificate/daytona-aimodelscompass-com`
- `Certificate/dex-daytona-aimodelscompass-com`
- `Certificate/proxy-daytona-aimodelscompass-com`

Apply it:

```bash
kubectl apply -f cert-manager-daytona.yaml
```

The certs create these Kubernetes TLS secrets:

```text
daytona/daytona.aimodelscompass.com-tls
daytona/dex.daytona.aimodelscompass.com-tls
daytona/proxy.daytona.aimodelscompass.com-tls
```

Watch issuance:

```bash
kubectl get certificate,certificaterequest,order,challenge -n daytona
```

Final expected certificate state:

```text
daytona-aimodelscompass-com         True
dex-daytona-aimodelscompass-com     True
proxy-daytona-aimodelscompass-com   True
```

Important certificate detail:

- `*.aimodelscompass.com` does not cover `dex.daytona.aimodelscompass.com`.
- `*.daytona.aimodelscompass.com` covers `dex.daytona...`, `harbor.daytona...`, and `proxy.daytona...`.
- `*.proxy.daytona.aimodelscompass.com` is also required for sandbox preview subdomains.
- Let's Encrypt rejects a cert request that includes both `*.daytona.aimodelscompass.com` and `harbor.daytona.aimodelscompass.com`, because the concrete name is redundant with the wildcard. The final manifest omits the redundant Harbor SAN.

## 10. Restart Daytona API And Proxy After TLS Is Ready

Restart API and proxy after the certs exist:

```bash
kubectl rollout restart deployment/daytona-api -n daytona
kubectl rollout restart deployment/daytona-proxy -n daytona

kubectl rollout status deployment/daytona-api -n daytona --timeout=180s
kubectl rollout status deployment/daytona-proxy -n daytona --timeout=180s
```

Verify all pods:

```bash
kubectl get pods -n daytona
```

Expected API/proxy state:

```text
daytona-api     1/1 Running
daytona-proxy   1/1 Running
```

## 11. Validate API Startup

Check API logs:

```bash
kubectl logs -n daytona deploy/daytona-api --tail=100
```

Healthy startup includes:

```text
Nest application successfully started
Daytona API is running on: http://0.0.0.0:3000/api
```

The original API crash was caused by Dex using a missing TLS secret, which made ingress-nginx serve its default self-signed certificate:

```text
Failed to fetch OpenID configuration: self-signed certificate
```

The fix was issuing `dex.daytona.aimodelscompass.com-tls` with cert-manager and restarting `daytona-api`.

## 12. Login Credentials

The deployed Dex static login is:

```text
Username: admin
Password: password
Email: dev@daytona.io
```

The deployed Dex ConfigMap confirms:

```bash
kubectl get configmap -n daytona daytona-dex-config -o yaml
```

## 13. Fix Failed Default Snapshot

After TLS was fixed, sandbox creation initially failed with:

```text
daytona.common.errors.DaytonaValidationError: Failed to create sandbox: Snapshot default-snapshot is error
```

The API logs showed the root cause:

```text
PULL_SNAPSHOT job failed:
Get "https://harbor.daytona.aimodelscompass.com/v2/":
tls: failed to verify certificate:
x509: certificate is valid for ingress.local, not harbor.daytona.aimodelscompass.com
```

This happened because the `default-snapshot` was created before Harbor had a valid TLS certificate. The stale failed DB row was removed so the API could recreate it.

Inspect the snapshot:

```bash
kubectl exec -n daytona daytona-postgresql-0 -- \
  env PGPASSWORD=pass psql -U user -d daytona \
  -c "select id,name,state,\"errorReason\",ref,\"updatedAt\" from snapshot where name='default-snapshot';"
```

Confirm no sandboxes exist before deleting the seed snapshot:

```bash
kubectl exec -n daytona daytona-postgresql-0 -- \
  env PGPASSWORD=pass psql -U user -d daytona \
  -c "select id,name,state from sandbox;"
```

Delete only the failed default snapshot:

```bash
kubectl exec -n daytona daytona-postgresql-0 -- \
  env PGPASSWORD=pass psql -U user -d daytona \
  -c "delete from snapshot where name='default-snapshot' returning id,name,state,\"errorReason\";"
```

Restart the API:

```bash
kubectl rollout restart deployment/daytona-api -n daytona
kubectl rollout status deployment/daytona-api -n daytona --timeout=180s
```

Verify the recreated snapshot:

```bash
kubectl exec -n daytona daytona-postgresql-0 -- \
  env PGPASSWORD=pass psql -U user -d daytona \
  -c "select id,name,state,\"errorReason\",ref,\"updatedAt\" from snapshot where name='default-snapshot';"
```

Expected state:

```text
default-snapshot   active
```

## 14. Final Verification Commands

Check all pods:

```bash
kubectl get pods -n daytona
```

Check certs:

```bash
kubectl get certificate -n daytona
```

Check TLS secrets:

```bash
kubectl get secret -n daytona \
  daytona.aimodelscompass.com-tls \
  dex.daytona.aimodelscompass.com-tls \
  proxy.daytona.aimodelscompass.com-tls
```

Check ingress:

```bash
kubectl get ingress -n daytona -o wide
```

Check runner manager:

```bash
kubectl logs -n daytona deploy/daytona-runnermanager --tail=100
```

Healthy runner-manager logs include a registered ready runner:

```text
Found 1 runner instances from provider
status=ready, registered=true
Average availability score for region us
```

Check Kata RuntimeClass:

```bash
kubectl get runtimeclass kata-qemu -o yaml
```

Check that Daytona runner pods are running on the Kata node pool:

```bash
kubectl get pods -n daytona -l app.kubernetes.io/component=runner -o wide
kubectl get nodes -L daytona-role,daytona-sandbox-c,kata-containers
```

## 15. Files Updated

This runbook uses these Daytona chart files:

```text
cert-manager-daytona.yaml
DAYTONA_GKE_DEPLOYMENT_GUIDE.md
```

## 16. Deleting And Recreating The Cluster

If the GKE cluster is deleted, all Kubernetes resources in that cluster are deleted too, including the cert-manager resources and the issued TLS secrets:

```text
daytona.aimodelscompass.com-tls
dex.daytona.aimodelscompass.com-tls
proxy.daytona.aimodelscompass.com-tls
```

When a new cluster is created, the Let's Encrypt certificates must be issued again. They do not need to be created manually, but the cert-manager setup must be recreated:

```bash
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --set crds.enabled=true

kubectl create secret generic cloudflare-api-token-secret \
  -n cert-manager \
  --from-literal=api-token='<cloudflare-api-token>'

kubectl apply -f cert-manager-daytona.yaml
```

cert-manager will then request fresh certificates from Let's Encrypt and recreate the TLS secrets in the `daytona` namespace.

Be careful with repeated delete/recreate cycles. Let's Encrypt has rate limits, including duplicate certificate limits. A normal cluster rebuild is fine, but repeated rebuilds in a short period can temporarily block production certificate issuance. For repeated testing, use the Let's Encrypt staging ACME endpoint in the `ClusterIssuer`, then switch back to production when the deployment is stable:

```yaml
server: https://acme-staging-v02.api.letsencrypt.org/directory
```

Production endpoint:

```yaml
server: https://acme-v02.api.letsencrypt.org/directory
```
