# Tailscale BYOD → Istio Gateway API → `*.conal.test` on EKS

A working demo: a client's **personal, unmanaged laptop** joins your tailnet and browses
`https://hello.conal.test` — a workload running in your EKS cluster — with no VPN client,
no public load balancer, no inbound security-group rule, and no public DNS record.

This is the Tailscale
[Gateway API custom-domain guide](https://tailscale.com/docs/solutions/kubernetes-operator-byod-gateway-api)
rebuilt on **Istio** instead of Envoy Gateway, and on **Route 53 private DNS** instead of Pi-hole.

> ### Two things the upstream guide gets you wrong here
>
> **1. "BYOD" in that doc means *bring your own **domain***, not *bring your own **device***.**
> It is entirely about serving custom hostnames instead of `*.ts.net`. There is no
> device-enrollment content in it at all. You asked for the device story, so this repo
> delivers both: the custom-domain plumbing *and* the access-control layer that makes it
> safe to point an unmanaged device at it. The device half lives in
> [`policy/tailnet-policy.hujson`](policy/tailnet-policy.hujson) and [`CLIENT.md`](CLIENT.md).
>
> **2. The guide's cert-manager step cannot work for `conal.test`.**
> `.test` is reserved by [RFC 6761](https://www.rfc-editor.org/rfc/rfc6761#section-6.2) as a
> special-use TLD. No public CA will ever issue for it — Let's Encrypt cannot validate a name
> it cannot resolve, and the `letsencrypt-prod` ClusterIssuer in the doc will sit in
> `Pending` forever. We issue from a **private CA** that cert-manager generates in-cluster,
> and the client trusts that one CA root. See [Trade-offs](#trade-offs) for why this is the
> honest cost of a reserved TLD, and what to do if you'd rather avoid it.

---

## Architecture

```
  Client's personal laptop (tailnet member, device-approved)
        │
        │  1. resolves hello.conal.test
        │     MagicDNS split-DNS sends *.conal.test → 100.x.y.z (tailnet IP of conal-dns)
        ▼
  ┌──────────────────────────────────────────────────────────────────────┐
  │  EKS cluster                                                         │
  │                                                                      │
  │   conal-dns  (CoreDNS, ns tailscale)                                 │
  │     exposed by loadBalancerClass: tailscale                          │
  │     forwards conal.test → VPC resolver → Route 53 private zone       │
  │     answers: hello.conal.test = 100.a.b.c                            │
  │                                                                      │
  │   ← 2. client connects to 100.a.b.c:443 over WireGuard               │
  │                                                                      │
  │   conal-istio  (Istio gateway Service, ns istio-ingress)             │
  │     exposed by loadBalancerClass: tailscale   ← the whole trick      │
  │     terminates TLS with a *.conal.test cert from the private CA      │
  │                                                                      │
  │   ← 3. HTTPRoute matches Host: hello.conal.test                      │
  │                                                                      │
  │   whoami  (ns demo, ClusterIP only)                                  │
  │                                                                      │
  │   ExternalDNS → writes hello.conal.test A 100.a.b.c into Route 53    │
  └──────────────────────────────────────────────────────────────────────┘
```

**The load balancer is the point.** `spec.loadBalancerClass: tailscale` tells the AWS cloud
controller and the AWS Load Balancer Controller to *ignore* this Service, and tells the
Tailscale operator to claim it. You get no NLB, no public IP, no `0.0.0.0/0` ingress rule,
and nothing to pay for. The gateway's only address is a `100.64.0.0/10` tailnet address
reachable solely by devices your policy permits.

### Why four moving parts and not one

| Component | Why it's here | Could you drop it? |
|---|---|---|
| Tailscale operator | Turns `loadBalancerClass: tailscale` into a tailnet node | No — this is the integration |
| Istio + Gateway API | Host-based routing, TLS termination, one entry point for N apps | Yes, if you only ever expose one Service — then just put `loadBalancerClass: tailscale` on it directly and skip Istio entirely |
| cert-manager | Issues + auto-renews `*.conal.test` from a private CA | Yes, if you serve plain HTTP (still WireGuard-encrypted) |
| ExternalDNS | Writes Route 53 records so you never hand-maintain them | Yes, for a 1-app demo — create the A record by hand |
| CoreDNS forwarder | Makes the Route 53 *private* zone resolvable from *off*-VPC tailnet devices | Only if you buy a Route 53 Resolver inbound endpoint instead (~$180/mo) |

---

## Prerequisites

- EKS cluster, `kubectl` admin context, `helm` ≥ 3.8, `aws` CLI, `eksctl` (for IRSA)
- Route 53 **private** hosted zone `conal.test` associated with the cluster's VPC ✅ (you have this)
- Tailscale tailnet, Admin role
- `jq`

---

## Step 0 — Tailnet policy and OAuth client

Do this **first**. The operator cannot start without the tags existing.

1. Open the [access controls page](https://login.tailscale.com/admin/acls) and merge in
   [`policy/tailnet-policy.hujson`](policy/tailnet-policy.hujson). Read the comments — that
   file *is* the BYOD security model. Replace `contractor@example.com` with the real identity.
2. Create an OAuth client at the
   [Trust credentials page](https://login.tailscale.com/admin/settings/oauth):
   - Scopes: **Devices › Core** (read+write), **Keys › Auth Keys** (read+write), **General › Services** (read+write)
   - Tags: `tag:k8s-operator`
3. Export the credentials:

```bash
export TS_OAUTH_CLIENT_ID='...'
export TS_OAUTH_CLIENT_SECRET='...'
```

4. Turn on **device approval** (Settings → Device management). For BYOD this is not optional —
   it is the control that stops an unapproved personal machine from reaching anything the
   moment someone signs in.

---

## Step 1 — Install the platform

```bash
cd /home/ubuntu/tailscale-istio-byod
export AWS_REGION=eu-west-1          # your region
export EKS_CLUSTER_NAME=your-cluster # your cluster
./install.sh
```

`install.sh` is deliberately readable and idempotent. In order, it installs:

1. **Gateway API CRDs** — before cert-manager and Istio, because both only check for them at startup
2. **cert-manager** with `config.gatewayAPI.enabled=true` (the Gateway integration is no longer a
   feature gate as of 1.15, but it is still off by default)
3. **Istio** `base` + `istiod` via Helm — that is all the Gateway API needs; istiod auto-provisions
   a Deployment + Service per `Gateway` resource, so there is no separate ingress-gateway install
4. **Tailscale operator** via Helm
5. **ExternalDNS** with an IRSA role scoped to Route 53

---

## Step 2 — Apply the manifests

```bash
kubectl apply -f manifests/
```

What each file does:

| File | Resource | Note |
|---|---|---|
| `00-namespaces.yaml` | `istio-ingress`, `demo` | `tailscale` + `cert-manager` are made by Helm |
| `10-private-ca.yaml` | selfSigned bootstrap → root CA Certificate → `conal-test-ca` ClusterIssuer | The CA key never leaves the cluster |
| `20-gateway.yaml` | ConfigMap + `Gateway` | **The important file** — see below |
| `30-tailnet-dns.yaml` | CoreDNS Deployment + tailnet `Service` | Makes the private zone resolvable off-VPC |
| `50-demo-app.yaml` | `whoami` Deployment, Service, `HTTPRoute` | The thing you actually show the client |

### The one adaptation that matters: Istio's generated Service

Envoy Gateway lets you set `loadBalancerClass` on an `EnvoyProxy` CR. Istio has no such CR —
it generates the gateway Deployment and Service itself from the `Gateway` resource. You
reach into that generated Service with `spec.infrastructure.parametersRef`, pointing at a
**ConfigMap in the same namespace as the Gateway**, whose keys are the generated resource
kinds and whose values are strategic-merge patches:

```yaml
# manifests/20-gateway.yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: conal-gw-options
  namespace: istio-ingress
data:
  service: |
    metadata:
      annotations:
        tailscale.com/hostname: conal-gw
        tailscale.com/tags: "tag:k8s-gateway"
    spec:
      type: LoadBalancer
      loadBalancerClass: tailscale
```

Only an allow-list of Service fields is patchable — `metadata.labels`,
`metadata.annotations`, `spec.type`, `spec.loadBalancerClass`,
`spec.loadBalancerSourceRanges`, `spec.externalTrafficPolicy`,
`spec.internalTrafficPolicy`, `spec.healthCheckNodePort`. **A patch touching anything
outside that list fails silently** — no event, no error, the field is just dropped. If the
Service comes up without `loadBalancerClass`, that is the first thing to check.

`spec.infrastructure.annotations` would also carry the Tailscale annotations, but it copies
them to the *Deployment* as well. Keeping everything in the ConfigMap means one place to look.

> **Tags are applied at device-provision time only.** Changing `tailscale.com/tags` later
> does nothing until the Service is deleted and recreated. Get `tag:k8s-gateway` right before
> you first apply, or expect to `kubectl delete gateway conal -n istio-ingress` and reapply.

---

## Step 3 — Split DNS

Get the tailnet address the operator assigned to the DNS forwarder:

```bash
kubectl get svc conal-dns -n tailscale -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
```

Then in the admin console → **DNS** → **Add nameserver** → **Custom**:

- Nameserver: that `100.x.y.z` address
- **Restrict to search domain**: on
- Search domain: `conal.test`

Scoping it to the search domain matters — without it you have pointed every device's entire
DNS at a pod in your cluster.

---

## Step 4 — Verify

```bash
./verify.sh
```

It asserts, in order: the Gateway is `Programmed` with a `100.x` address, the certificate is
`Ready` and signed by your CA, the Route 53 private zone has the A record ExternalDNS wrote,
and `curl` over the tailnet returns 200 with a valid chain.

Expected Gateway state:

```
NAME    CLASS   ADDRESS           PROGRAMMED   AGE
conal   istio   100.102.116.165   True         2m
```

---

## Step 5 — The client's side

Hand them [`CLIENT.md`](CLIENT.md). It is written for someone who has never used Tailscale:
install, sign in, trust the CA, open the URL. Four steps, no cluster knowledge.

---

## Adding the second service (the actual payoff)

Once the gateway exists, onboarding an app is **one file**. No DNS ticket, no cert request,
no load balancer:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: grafana
  namespace: demo
spec:
  parentRefs:
    - name: conal
      namespace: istio-ingress
      sectionName: https
  hostnames: ["grafana.conal.test"]
  rules:
    - backendRefs: [{ name: grafana, port: 3000 }]
```

Apply it and ExternalDNS writes `grafana.conal.test` into Route 53 within one sync interval;
the wildcard cert already covers it. This is the line to land with the client.

---

## Trade-offs

Things worth saying out loud rather than discovering in front of the client.

**The private CA is real friction.** Every BYOD device must install a root certificate, which
is a meaningful ask on a machine you don't own and a step a security-minded contractor *should*
push back on. Three ways out, in order of preference:

1. **Use a domain you actually own** (`conal.example.com`) with a Route 53 private zone and
   cert-manager DNS-01. Public CA, publicly trusted, zero client-side steps, and the records
   still only resolve inside the tailnet. This is what I'd recommend for anything past a demo.
2. **Serve plain HTTP.** Every byte is still WireGuard-encrypted device-to-cluster, which is
   genuinely stronger than TLS-to-a-public-ALB. The browser padlock is absent, which is a
   presentation problem, not a security one.
3. **Keep `*.ts.net`.** Tailscale issues real publicly-trusted certs for MagicDNS names for
   free. You lose the custom domain, which is the entire thing this guide exists to solve.

**The app cannot see who the user is.** The Tailscale proxy DNATs traffic to the gateway's
ClusterIP, so the source IP your pod observes is the *proxy pod's* IP, not the client's
tailnet address — and no identity header is injected. Do not build authorization on source IP
here. For per-user authorization, put Tailscale's API server proxy or an identity-aware proxy
in the path, or have the app do its own OIDC.

**Single proxy pod = a restart is an outage.** We chose the standalone proxy for legibility:
one StatefulSet pod per exposed Service. When it restarts, the tailnet address is briefly
unreachable. For anything load-bearing, pre-provision a `ProxyGroup` of type `ingress` and
attach with `tailscale.com/proxy-group: ingress-proxies` — multiple replicas, no restart gap,
at the cost of extra RBAC and one more CR to explain.

**`nodePorts` are still allocated.** A `type: LoadBalancer` Service gets nodePorts even with a
non-cloud `loadBalancerClass`. They are not reachable from outside the VPC, but
`allocateLoadBalancerNodePorts: false` would close them — it is *not* on Istio's patch
allow-list, so it would have to be patched onto the Service post-creation, which fights
istiod's reconciler. Living with them is the pragmatic call.

**Route 53 rate limits.** Five requests/sec/account, account-wide. ExternalDNS runs with
`--interval=5m` and `--events` here; if you share the account with other ExternalDNS
instances, raise the interval before you get throttled.

---

## Sources

- [Tailscale: custom domains with Gateway API](https://tailscale.com/docs/solutions/kubernetes-operator-byod-gateway-api) — the guide this adapts
- [Tailscale: install the Kubernetes operator](https://tailscale.com/docs/kubernetes-operator/install-operator)
- [Tailscale: expose a workload at layer 3](https://tailscale.com/docs/kubernetes-operator/ingress/expose-workload-to-tailnet-l3)
- [Tailscale: operator tag customization](https://tailscale.com/docs/kubernetes-operator/reference/tags)
- [Istio: Kubernetes Gateway API](https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/) — `infrastructure.parametersRef`
- [AKS Istio Gateway API docs](https://learn.microsoft.com/en-us/azure/aks/istio-gateway-api) — the concrete patchable-field allow-list
- [cert-manager: Gateway API integration](https://cert-manager.io/docs/usage/gateway/)
- [ExternalDNS: AWS tutorial](https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/aws/)
- [GEP-4661: Gateway Service Scoping](https://github.com/kubernetes-sigs/gateway-api/issues/4661) — upstream work to standardize `loadBalancerClass`
