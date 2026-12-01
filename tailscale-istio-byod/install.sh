#!/usr/bin/env bash
#
# Platform install for the Tailscale BYOD → Istio → *.conal.test demo.
# Idempotent: safe to re-run. Read it before you run it.
#
#   export AWS_REGION=eu-west-1
#   export EKS_CLUSTER_NAME=your-cluster
#   export TS_OAUTH_CLIENT_ID=...
#   export TS_OAUTH_CLIENT_SECRET=...
#   ./install.sh
#
set -euo pipefail

DOMAIN="${DOMAIN:-conal.test}"
TXT_OWNER_ID="${TXT_OWNER_ID:-conal-eks}"
EXTERNALDNS_NS="${EXTERNALDNS_NS:-external-dns}"

# Gateway API CRD bundle. Istio pins a tested range per release — if istiod logs
# an unsupported-version warning, drop this to the version in Istio's release
# notes rather than chasing the newest tag.
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.3.0}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Preflight ────────────────────────────────────────────────────────────────
for v in AWS_REGION EKS_CLUSTER_NAME TS_OAUTH_CLIENT_ID TS_OAUTH_CLIENT_SECRET; do
  if [[ -z "${!v:-}" ]]; then echo "✗ \$$v is not set" >&2; exit 1; fi
done
for b in kubectl helm aws eksctl jq; do
  command -v "$b" >/dev/null || { echo "✗ $b not found in PATH" >&2; exit 1; }
done

echo "▸ Cluster: $(kubectl config current-context)"
echo "▸ Region:  ${AWS_REGION}"

# Fail early and loudly if the private zone isn't there, rather than after
# twenty minutes of Helm.
ZONE_ID="$(aws route53 list-hosted-zones \
  --query "HostedZones[?Name=='${DOMAIN}.' && Config.PrivateZone==\`true\`].Id" \
  --output text | sed 's|/hostedzone/||')"
if [[ -z "${ZONE_ID}" ]]; then
  echo "✗ No PRIVATE Route 53 hosted zone for ${DOMAIN}. Check credentials/account." >&2
  exit 1
fi
echo "▸ Route 53 private zone for ${DOMAIN}: ${ZONE_ID}"

# ── 1. Gateway API CRDs ──────────────────────────────────────────────────────
# First, deliberately. Both cert-manager and istiod only probe for these CRDs at
# startup — install them later and you get a silently disabled integration until
# you restart the pods.
echo "▸ Installing Gateway API CRDs ${GATEWAY_API_VERSION}"
kubectl apply --server-side -f \
  "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

# ── 2. cert-manager ──────────────────────────────────────────────────────────
echo "▸ Installing cert-manager (Gateway API integration on)"
helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true \
  --set config.apiVersion="controller.config.cert-manager.io/v1alpha1" \
  --set config.kind="ControllerConfiguration" \
  --set config.gatewayAPI.enabled=true \
  --wait

# Belt and braces: if cert-manager was already installed before the CRDs landed,
# the Gateway watch never started. Restarting is cheap and fixes the common case.
kubectl rollout restart deployment cert-manager -n cert-manager
kubectl rollout status  deployment cert-manager -n cert-manager --timeout=180s

# ── 3. Istio ─────────────────────────────────────────────────────────────────
# base + istiod is everything the Gateway API needs. There is no separate
# ingress-gateway chart to install: istiod watches Gateway resources and
# provisions a Deployment + Service per Gateway. Needs Istio >= 1.24 for
# spec.infrastructure.parametersRef.
echo "▸ Installing Istio"
helm repo add istio https://istio-release.storage.googleapis.com/charts --force-update >/dev/null
helm upgrade --install istio-base istio/base \
  --namespace istio-system --create-namespace --wait
helm upgrade --install istiod istio/istiod \
  --namespace istio-system --wait
kubectl get deploy istiod -n istio-system \
  -o jsonpath='▸ istiod image: {.spec.template.spec.containers[0].image}{"\n"}'

# ── 4. Tailscale operator ────────────────────────────────────────────────────
# proxyConfig.defaultTags is a comma-separated STRING (operatorConfig.defaultTags
# is a list) — a chart quirk worth knowing. We leave it at tag:k8s and set
# per-Service tags with the tailscale.com/tags annotation instead, so the gateway
# and the DNS forwarder can be granted separately in the tailnet policy.
echo "▸ Installing Tailscale operator"
helm repo add tailscale https://pkgs.tailscale.com/helmcharts --force-update >/dev/null
helm upgrade --install tailscale-operator tailscale/tailscale-operator \
  --namespace tailscale --create-namespace \
  --set-string oauth.clientId="${TS_OAUTH_CLIENT_ID}" \
  --set-string oauth.clientSecret="${TS_OAUTH_CLIENT_SECRET}" \
  --set-string operatorConfig.hostname="k8s-conal" \
  --wait

# ── 5. ExternalDNS with IRSA ─────────────────────────────────────────────────
echo "▸ Configuring ExternalDNS IAM + IRSA"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/ExternalDNSConalTest"

if ! aws iam get-policy --policy-arn "${POLICY_ARN}" >/dev/null 2>&1; then
  aws iam create-policy \
    --policy-name ExternalDNSConalTest \
    --policy-document "file://${here}/policy/external-dns-iam-policy.json" >/dev/null
  echo "  created ${POLICY_ARN}"
else
  echo "  ${POLICY_ARN} already exists"
fi

eksctl utils associate-iam-oidc-provider \
  --cluster "${EKS_CLUSTER_NAME}" --region "${AWS_REGION}" --approve

kubectl create namespace "${EXTERNALDNS_NS}" --dry-run=client -o yaml | kubectl apply -f -

eksctl create iamserviceaccount \
  --cluster "${EKS_CLUSTER_NAME}" --region "${AWS_REGION}" \
  --name external-dns --namespace "${EXTERNALDNS_NS}" \
  --attach-policy-arn "${POLICY_ARN}" \
  --override-existing-serviceaccounts --approve

echo "▸ Installing ExternalDNS"
values="$(mktemp)"
sed -e "s|__AWS_REGION__|${AWS_REGION}|g" \
    -e "s|__TXT_OWNER_ID__|${TXT_OWNER_ID}|g" \
    -e "s|__DOMAIN__|${DOMAIN}|g" \
    "${here}/helm/external-dns-values.yaml" > "${values}"

helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ --force-update >/dev/null
helm upgrade --install external-dns external-dns/external-dns \
  --namespace "${EXTERNALDNS_NS}" -f "${values}" --wait
rm -f "${values}"

cat <<EOF

✅ Platform installed.

Next:
  1. kubectl apply -f ${here}/manifests/
  2. Wait for the tailnet address:
       kubectl get svc conal-dns -n tailscale -w
  3. Add it as a split-DNS nameserver for ${DOMAIN} in the admin console
     (DNS → Add nameserver → Custom → Restrict to search domain).
  4. ${here}/verify.sh
EOF
