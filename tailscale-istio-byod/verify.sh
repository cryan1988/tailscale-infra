#!/usr/bin/env bash
#
# Checks the demo end to end, in dependency order, and tells you which layer
# broke rather than just that something did.
set -uo pipefail

DOMAIN="${DOMAIN:-conal.test}"
HOST="${HOST:-hello.${DOMAIN}}"
GW_NS=istio-ingress
GW_NAME=conal
GW_SVC="${GW_NAME}-istio"   # istiod names it <gateway>-<gatewayclass>

fail=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=1; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; }
step() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# ── 1. Istio ─────────────────────────────────────────────────────────────────
step "1. Istio GatewayClass"
if kubectl get gatewayclass istio >/dev/null 2>&1; then
  ok "GatewayClass 'istio' exists"
else
  bad "GatewayClass 'istio' missing — istiod not installed, or Gateway API CRDs came after it"
fi

# ── 2. The silent-failure check ──────────────────────────────────────────────
# Istio drops ConfigMap patches touching fields outside its allow-list without
# emitting an event. This is the single most likely thing to be wrong, so it is
# checked before anything that depends on it.
step "2. Generated Service claimed by Tailscale"
lbclass="$(kubectl get svc "${GW_SVC}" -n "${GW_NS}" -o jsonpath='{.spec.loadBalancerClass}' 2>/dev/null)"
if [[ "${lbclass}" == "tailscale" ]]; then
  ok "svc/${GW_SVC} has loadBalancerClass=tailscale"
elif [[ -z "${lbclass}" ]]; then
  bad "svc/${GW_SVC} has NO loadBalancerClass — the infrastructure.parametersRef patch did not apply"
  warn "check the ConfigMap is named conal-gw-options and lives in ${GW_NS} (same ns as the Gateway)"
  warn "an AWS NLB may now be provisioning. kubectl describe svc ${GW_SVC} -n ${GW_NS}"
else
  bad "svc/${GW_SVC} has loadBalancerClass=${lbclass}, expected tailscale"
fi

tshost="$(kubectl get svc "${GW_SVC}" -n "${GW_NS}" -o jsonpath='{.metadata.annotations.tailscale\.com/hostname}' 2>/dev/null)"
[[ -n "${tshost}" ]] && ok "tailscale.com/hostname=${tshost}" \
                     || warn "no tailscale.com/hostname annotation; node will get a generated name"

# ── 3. Gateway programmed ────────────────────────────────────────────────────
step "3. Gateway programmed with a tailnet address"
prog="$(kubectl get gateway "${GW_NAME}" -n "${GW_NS}" \
  -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)"
addr="$(kubectl get gateway "${GW_NAME}" -n "${GW_NS}" \
  -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)"

[[ "${prog}" == "True" ]] && ok "Programmed=True" || bad "Programmed=${prog:-<none>}"

if [[ "${addr}" =~ ^100\. ]]; then
  ok "address ${addr} (CGNAT range — tailnet)"
elif [[ -n "${addr}" ]]; then
  bad "address ${addr} is not a 100.64.0.0/10 tailnet address"
else
  bad "no address assigned — is the Tailscale proxy Pod running?"
  kubectl get pods -n tailscale 2>/dev/null | sed 's/^/      /'
fi

# ── 4. Certificate ───────────────────────────────────────────────────────────
step "4. Certificate from the private CA"
certready="$(kubectl get certificate wildcard-conal-test-tls -n "${GW_NS}" \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
if [[ "${certready}" == "True" ]]; then
  ok "wildcard-conal-test-tls Ready"
  kubectl get secret wildcard-conal-test-tls -n "${GW_NS}" \
    -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d \
    | openssl x509 -noout -subject -issuer -dates 2>/dev/null | sed 's/^/      /'
elif [[ -z "${certready}" ]]; then
  bad "no Certificate created — cert-manager's gateway-shim is not watching"
  warn "confirm config.gatewayAPI.enabled=true, then: kubectl rollout restart deploy/cert-manager -n cert-manager"
else
  bad "Certificate not Ready (${certready})"
  kubectl describe certificate wildcard-conal-test-tls -n "${GW_NS}" 2>/dev/null | tail -20 | sed 's/^/      /'
fi

# ── 5. DNS forwarder ─────────────────────────────────────────────────────────
step "5. conal.test resolver on the tailnet"
dnsaddr="$(kubectl get svc conal-dns -n tailscale \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)"
if [[ "${dnsaddr}" =~ ^100\. ]]; then
  ok "conal-dns reachable at ${dnsaddr}:53"
  echo "      → this is the IP to enter as a split-DNS nameserver for ${DOMAIN}"
else
  bad "conal-dns has no tailnet address yet"
fi

# ── 6. Route 53 ──────────────────────────────────────────────────────────────
step "6. Record written by ExternalDNS"
zone="$(aws route53 list-hosted-zones \
  --query "HostedZones[?Name=='${DOMAIN}.' && Config.PrivateZone==\`true\`].Id" \
  --output text 2>/dev/null | sed 's|/hostedzone/||')"
if [[ -n "${zone}" ]]; then
  rec="$(aws route53 list-resource-record-sets --hosted-zone-id "${zone}" \
    --query "ResourceRecordSets[?Name=='${HOST}.']" --output json 2>/dev/null)"
  if [[ "$(echo "${rec}" | jq 'length')" -gt 0 ]]; then
    rtype="$(echo "${rec}" | jq -r '.[0].Type')"
    rval="$(echo "${rec}" | jq -r '.[0].ResourceRecords[0].Value // .[0].AliasTarget.DNSName')"
    ok "${HOST} ${rtype} ${rval}"
    if [[ "${rtype}" == "CNAME" ]]; then
      warn "a CNAME means the operator published a MagicDNS hostname rather than an IP."
      warn "it still resolves for tailnet devices, but an A record to ${addr} is the intent."
    fi
  else
    bad "no record for ${HOST} — check ExternalDNS logs:"
    warn "kubectl logs -n external-dns deploy/external-dns --tail=50"
  fi
else
  warn "could not find the private zone (AWS credentials?); skipping"
fi

# ── 7. End to end ────────────────────────────────────────────────────────────
step "7. Request over the tailnet"
if ! command -v tailscale >/dev/null || ! tailscale status >/dev/null 2>&1; then
  warn "this host is not on the tailnet — run this section from an enrolled device"
elif [[ -z "${addr}" ]]; then
  warn "no gateway address; skipping"
else
  # Resolve via --resolve so the check works even before split DNS is configured.
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --resolve "${HOST}:443:${addr}" \
    --cacert <(kubectl get secret conal-test-ca -n cert-manager \
                 -o jsonpath='{.data.tls\.crt}' | base64 -d) \
    "https://${HOST}/" 2>/dev/null)"
  if [[ "${code}" == "200" ]]; then
    ok "GET https://${HOST}/ → 200, chain verified against the private CA"
  else
    bad "GET https://${HOST}/ → ${code:-connection failed}"
    warn "if this hangs, the tailnet policy likely does not grant you tag:k8s-gateway:443"
  fi

  redir="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --resolve "${HOST}:80:${addr}" "http://${HOST}/" 2>/dev/null)"
  [[ "${redir}" == "301" ]] && ok "GET http://${HOST}/ → 301 redirect" \
                           || warn "http→https redirect returned ${redir:-nothing}"
fi

# ── Result ───────────────────────────────────────────────────────────────────
if [[ ${fail} -eq 0 ]]; then
  printf '\n\033[32m✅ All checks passed.\033[0m Hand CLIENT.md to the client.\n'
else
  printf '\n\033[31m❌ Checks failed.\033[0m Work top-down — later layers depend on earlier ones.\n'
  exit 1
fi
