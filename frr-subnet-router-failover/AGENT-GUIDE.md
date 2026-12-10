# `tailscale-frr-primary` — integration guide

**Audience:** network engineers integrating the agent into an existing FRR + BGP
environment. **Scope:** what the agent is, how to install it, how to configure
it, and where the lab it was built in differs from a production DC.

Every example in this document uses real values from the validation lab — see
**[TOPOLOGY.md](TOPOLOGY.md)** for the diagram and the full value reference.
Nothing here is invented or placeholder. Items marked **[LAB]** are artefacts of
that specific environment (AWS, GRE, FRR in Docker) and are the ones to check
against yours rather than copy.

The lab is two subnet routers, `alpha` and `beta`, peered over GRE with a single
core router. Those names are deliberately neutral: the primary/standby role is
elected by Tailscale and moves between them, so naming a node after a role
guarantees the name eventually lies.

---

## 1. What problem it solves

Tailscale supports HA subnet routers: two nodes advertise the same on-prem
prefix, and Tailscale's control plane elects exactly one of them as **primary**.
All tailnet traffic for that prefix goes to the elected node.

That handles one direction. The other direction — your DC routing towards the
tailnet — is your BGP's business, and BGP has no idea which node Tailscale
elected. If the two disagree, traffic leaves via one node and returns via the
other. With `--snat-subnet-routes=false` (no source NAT, so the DC sees real
tailnet addresses) that asymmetry is visible to every stateful device in the
path.

Tailscale ships an answer for BIRD only (`--bird-socket`). FRR has no equivalent
control socket. **This agent is that missing piece for FRR.**

## 2. What it does

A small bash daemon on each subnet router. Every 2 seconds it:

1. Asks the local Tailscale daemon "am I the elected primary?"
   (`tailscale status --json` → `.Self.PrimaryRoutes`)
2. Asks the local FRR "what am I currently advertising?"
   (the tag on a static route)
3. If they disagree, changes FRR to match.

The BGP preference therefore follows the Tailscale election automatically, and
both directions always choose the same node.

### Three states, not two

| Role | FRR static tag | What the core sees | Effect |
|---|---|---|---|
| **primary** | 100 | community `65000:100`, local-pref 200 | preferred path |
| **passive** | 200 | community `65000:200`, local-pref 100, AS-path prepended | standby path, already installed |
| **down** | no route | nothing | withdrawn |

The passive node keeps advertising. That is the point: the backup path is
already in the core's BGP table, so a failover is a **best-path recomputation**,
not a route installation. There is no moment where the prefix is absent.

### It is a reconciler, not a trigger

Every poll re-reads reality from both sides. It never caches "what I pushed last
time". This matters: if FRR restarts and loses its config, a trigger-based agent
stays stuck forever because its cached state still says "primary" and nothing
re-adds the route. This agent notices within one poll and re-applies. The same
failure shape affects the BIRD integration
([tailscale/tailscale#17462](https://github.com/tailscale/tailscale/issues/17462)).

## 3. What it does NOT do

- It does not forward traffic. Your kernel and FRR do that.
- It does not configure BGP, tunnels, or IPsec. You do that; it only writes
  **one static route** and (optionally) calls `tailscale set`.
- It does not choose the primary. Tailscale's control plane does. The agent only
  observes the decision and mirrors it into BGP.
- It is not a watchdog. If the agent dies, FRR keeps advertising whatever it was
  last told. See §11.

## 4. Requirements

| | |
|---|---|
| OS | Linux with systemd (lab: Amazon Linux 2023) |
| Shell | bash 4+ |
| Packages | `jq`, Tailscale client, FRR with `bgpd` and `staticd` |
| Privileges | root (needs `vtysh` config access and `tailscale set`) |
| Tailscale | both nodes advertising the **same** prefix, both approved |
| Kernel | `net.ipv4.ip_forward=1`, `rp_filter=2` (see §9) |

## 5. Install

```bash
# 1. the agent
install -m 0755 tailscale-frr-primary /usr/local/sbin/tailscale-frr-primary

# 2. its configuration — edit before starting, see §6
install -m 0644 tailscale-frr-primary.env /etc/default/tailscale-frr-primary
vi /etc/default/tailscale-frr-primary

# 3. the unit
install -m 0644 tailscale-frr-primary.service \
    /etc/systemd/system/tailscale-frr-primary.service
systemctl daemon-reload
systemctl enable --now tailscale-frr-primary

# 4. confirm
systemctl status tailscale-frr-primary
journalctl -u tailscale-frr-primary --since '-5 min'
```

Install the same configuration on **both** members. Exactly one line differs:
`CORE_PEER`.

The shipped `.env` contains the lab's working values, so it will start as-is on
a lab-shaped network and needs editing for anything else. `LOCAL_ROUTES`,
`ADVERTISE` and `CORE_PEER` have **no built-in defaults** — if they are empty
the agent refuses to start rather than running silently:

```
refusing to start: LOCAL_ROUTES ADVERTISE not set in /etc/default/tailscale-frr-primary
```

> **[LAB] Check the systemd unit's ordering.** The shipped unit has
> `After=tailscaled.service docker.service`, because the lab runs FRR as a
> container and there is no `frr.service` to order against. **If you run FRR
> natively, change `docker.service` to `frr.service`** in both the `After=` and
> `Wants=` lines, or the agent races FRR on boot.

## 6. Configuration

All settings live in `/etc/default/tailscale-frr-primary`.

| Variable | Lab value | What it is |
|---|---|---|
| `LOCAL_ROUTES` | `172.31.16.0/20` | The on-prem prefix this node advertises **into the tailnet**. Must match `--advertise-routes` exactly. **No default.** |
| `ADVERTISE` | `100.64.0.0/10` | The prefix this node originates **into your BGP**, i.e. the tailnet range your DC needs to reach. **No default.** |
| `CORE_PEER` | `169.254.100.1` on alpha, `169.254.100.5` on beta | The BGP neighbour address of the core, as FRR knows it. **Differs per node. No default.** |
| `TS_IF` | `tailscale0` | Tailscale interface; the static's next hop. |
| `TAG_PRIMARY` | `100` | Route tag applied when elected primary. |
| `TAG_PASSIVE` | `200` | Route tag applied when standby. |
| `INTERVAL` | `2` | Seconds between polls. Also the worst-case role-detection delay. |
| `PEER_DOWN_POLLS` | `3` | Consecutive failed BGP checks before withdrawing from the tailnet. Reverse health only. |
| `PEER_UP_POLLS` | `5` | Consecutive good checks before re-advertising. Reverse health only. |
| `REVERSE_HEALTH` | `0` | Enable the FRR-health → Tailscale half. **Untested — see below.** |
| `TAILSCALE` | `tailscale` | Path to the Tailscale CLI. |
| `VTYSH` | `docker exec frr vtysh` | How to invoke vtysh. **[LAB]** — for native FRR, delete the line. See §8. |

### The critical one: `LOCAL_ROUTES`

This is compared against Tailscale's `.Self.PrimaryRoutes` with `grep -qxF` —
an exact, character-for-character string match.

In the lab it is `172.31.16.0/20`, which is the core's own subnet, not the whole
VPC. Getting this wrong is the single most expensive mistake available: if the
configured string differs from what the node advertises and control has
approved — even by a trailing space — then **every node decides it is passive,
forever**. There is no error. Both nodes advertise the standby path, the core
picks one on a tiebreak, traffic flows, and the whole thing looks healthy while
no election is happening at all. This cost half a day in the lab, with
`172.31.0.0/16` configured against an approved `172.31.16.0/20`.

Verify explicitly after any change:

```bash
tailscale debug prefs | jq -r '.AdvertiseRoutes[]'
tailscale status --json | jq -r '.Self.PrimaryRoutes[]?'
grep LOCAL_ROUTES /etc/default/tailscale-frr-primary
```

All three must agree exactly.

### Reverse health (`REVERSE_HEALTH`) — shipped off, untested

The second half of the design. If this node's BGP session to `CORE_PEER` is
down, the node cannot carry site traffic — but Tailscale does not know that and
will happily keep it as primary, sending tailnet traffic into a black hole.

With reverse health on, the agent calls `tailscale set --advertise-routes=""`
after `PEER_DOWN_POLLS` consecutive failures, which forces the control plane to
elect the other node. It restores the advertisement after `PEER_UP_POLLS` good
polls.

> **Shipped disabled (`REVERSE_HEALTH=0`) because it has not been tested.**
>
> The code is written and reviewed but has had no lab validation, so there is no
> basis for claiming it works. It is off so that an unexercised code path is not
> inherited unknowingly — not because it misbehaved.
>
> It is worth enabling. It is the only mechanism covering the "BGP failed over
> but Tailscale did not" case, which is otherwise **permanent** rather than
> transient: the core reroutes, Tailscale keeps the broken node elected, and
> tailnet→DC traffic keeps arriving at a node that cannot deliver it.
>
> To enable: set `REVERSE_HEALTH=1` and `systemctl restart
> tailscale-frr-primary`. Then run **Test 5**, which exercises it end to end.

> **Caution before enabling:** `tailscale set --advertise-routes=`
> **replaces the full list** of advertised routes on that node. If your subnet
> routers advertise anything beyond `LOCAL_ROUTES`, reverse health will remove
> it. Either put every advertised prefix in `LOCAL_ROUTES`, or leave reverse
> health off and monitor the BGP session externally.

## 7. The BGP contract

The agent writes exactly one thing. On the lab's elected primary that is:

```
ip route 100.64.0.0/10 tailscale0 tag 100
```

Everything else is routing policy you supply. The lab's three configurations are
in this repository as `frr.conf.alpha`, `frr.conf.beta` and `frr.conf.core` —
diff alpha against beta to see exactly what differs per node. The essentials:

### On each subnet router — turn the tag into a signal

```
ip prefix-list TS-ORIGINATE seq 5 permit 100.64.0.0/10

route-map TS-ROLE permit 10
 match ip address prefix-list TS-ORIGINATE
 match tag 100
 set community 65000:100
 set metric 100
route-map TS-ROLE permit 20
 match ip address prefix-list TS-ORIGINATE
 match tag 200
 set community 65000:200
 set metric 200
route-map TS-ROLE deny 99

router bgp 65002
 bgp router-id 172.16.0.28
 neighbor 169.254.100.1 remote-as 65000
 neighbor 169.254.100.1 timers 3 9
 address-family ipv4 unicast
  redistribute static route-map TS-ROLE
  neighbor 169.254.100.1 route-map TS-OUT out
```

Those are `alpha`'s values. On `beta` the ASN is `65003`, the router-id
`172.16.0.23`, and the neighbour `169.254.100.5`.

The standby path is also prepended — belt and braces, see below:

```
route-map TS-OUT permit 10
 match community TS-PRIMARY
route-map TS-OUT permit 20
 match community TS-PASSIVE
 set as-path prepend 65002 65002 65002
route-map TS-OUT deny 99
```

### On the core — turn the signal into a preference

```
bgp community-list standard TS-PRIMARY seq 5 permit 65000:100
bgp community-list standard TS-PASSIVE seq 5 permit 65000:200

ip prefix-list FROM-TS seq 1 deny 172.31.0.0/16 le 32
ip prefix-list FROM-TS seq 5 permit 100.64.0.0/10
ip prefix-list FROM-TS seq 20 deny any

route-map FROM-TS-RTR permit 10
 match community TS-PRIMARY
 match ip address prefix-list FROM-TS
 set local-preference 200
route-map FROM-TS-RTR permit 20
 match community TS-PASSIVE
 match ip address prefix-list FROM-TS
 set local-preference 100
route-map FROM-TS-RTR permit 30
 match ip address prefix-list FROM-TS
 set local-preference 50
route-map FROM-TS-RTR deny 99
```

`FROM-TS seq 1` is worth copying whatever else you change: it refuses anything
inside the DC's own address space, however specific, so a misconfigured subnet
router cannot advertise your own prefixes back at you.

### Why there are three mechanisms for one decision

Local-preference decides, because BGP evaluates it before AS-path length and
before MED. The metric and the prepend never come into play in normal operation.

That redundancy is deliberate. **If communities are stripped at the eBGP
boundary** — common policy, especially in carrier networks — clause 30 drops
both paths to local-pref 50, and the AS-path prepend becomes the tiebreak. The
primary still wins. The design degrades gracefully instead of failing silently.

> **Check:** FRR sends communities to eBGP peers by default. Cisco IOS and
> Junos do **not** — you will need `send-community` / `community` in the export
> policy, or you will be running on the prepend fallback without realising it.

## 8. Docker-specific items **[LAB]**

The lab runs FRR as a container (`quay.io/frrouting/frr:10.4.5`, host network
namespace, caps `NET_ADMIN NET_RAW SYS_ADMIN`). If you run FRR natively these
all disappear — but check each one.

| Item | In the lab | Native FRR |
|---|---|---|
| vtysh invocation | `VTYSH="docker exec frr vtysh"` | `VTYSH="vtysh"` (the default — delete the line) |
| FRR logs | `docker logs frr` | `journalctl -u frr` |
| systemd ordering | `After=docker.service` | `After=frr.service` |
| Enabling a daemon (e.g. `bfdd`) | edit `/etc/frr/daemons` in the image and restart the container — which briefly drops the statics | `systemctl restart frr` |
| vtysh banner workaround | `vtysh_json()` strips a `Can't open configuration file` banner the container prints on every call | harmless, leave it in place |
| Kernel FIB | host netns means FRR installs into the host FIB, so `ip route` on the host shows real state | same |

Nothing else in the agent is container-aware. `VTYSH` is the only variable that
needs to change.

## 9. Adapting to your environment — checklist

Work through this before the first test.

### Transport: GRE vs IPsec

The agent is transport-agnostic. It only needs FRR to have a BGP session whose
neighbour address you can put in `CORE_PEER`. But:

- **Route-based IPsec** (VTI / XFRM interface) behaves exactly like the lab's
  GRE tunnels. `CORE_PEER` is the tunnel inner address. No changes needed.
- **Policy-based IPsec** gives you no interface to run BGP over. You will need
  either a route-based setup or BGP over a separate transport. The agent is
  unaffected either way, but the reverse-health check depends on the BGP session
  reflecting tunnel liveness — verify that it does.
- **Azure VPN Gateway** peers over APIPA addresses (`169.254.21.x`) with ASN
  65515 by default. Those go in `CORE_PEER` directly. Note that Azure VPN
  Gateway does **not** support BFD, so failure detection on that leg is the BGP
  hold timer.

> **[LAB] Tunnel-endpoint recursion.** Both lab subnet routers carry a static
> host route, `172.31.31.155/32 via 172.16.0.1 dev ens5`, pinning the remote GRE
> endpoint to the underlay. It is needed because `172.31.31.155` falls inside
> `172.31.16.0/20`, which those routers learn *over the tunnel* — so without the
> pin each tunnel resolves through itself and collapses. **Any tunnel has this
> failure mode.** Check whether your IPsec peer address could be learned via BGP
> over the tunnel it establishes, and if so pin it — persistently, in your
> network configuration, not with a bare `ip route add` that disappears on
> reboot.

### Addressing

> **⚠ Read this one carefully.** The lab sets `ADVERTISE="100.64.0.0/10"` — the
> Tailscale CGNAT range. That is also RFC 6598 shared address space, which
> carriers commonly use for their own CGNAT. **If 100.64.0.0/10 is already in
> use in your network, you cannot originate it into your core.**
>
> Options: originate a more specific range covering only the tailnet addresses
> in use; terminate the tailnet route in a dedicated VRF; or use Tailscale's
> IPv6 ULA range (`fd7a:115c:a1e0::/48`), which does not collide. Decide this
> before anything else — it changes the design.

### MTU

Tailscale's interface MTU is 1280. The lab's GRE tunnels are 1400. Your tunnel
will also be below 1500 (GRE ≈ 1476, IPsec ≈ 1400 or less depending on cipher).

There is **no MSS clamping in the lab configuration**. It works there because
PMTUD works inside a VPC. In a DC where ICMP is filtered it will black-hole
large TCP flows in a way that looks like a routing fault. Add a clamp:

```bash
iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN \
         -j TCPMSS --clamp-mss-to-pmtu
```

### Kernel settings

Ship `99-tailscale-subnet-router.conf` into `/etc/sysctl.d/` and run
`sysctl --system`:

```
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 2      # loose, NOT strict
net.ipv4.conf.default.rp_filter = 2
```

Loose reverse-path filtering is **required**, not optional. With
`--snat-subnet-routes=false`, return traffic arrives with original tailnet
source addresses whose route lives in Tailscale's policy-routing table 52, not
`main`. Strict RPF (`=1`) drops those packets. Setting these by hand works until
the first reboot, after which the pair breaks in a way that looks like a routing
fault rather than a configuration one.

### Tailscale settings

```bash
tailscale set --snat-subnet-routes=false     # NoSNAT: true
tailscale set --stateful-filtering=false     # required with an HA pair + no SNAT
tailscale set --auto-update=false            # see below
```

- **Stateful filtering must be off.** Recent clients default it on. With an HA
  pair and no SNAT, return traffic can legitimately arrive at a node that never
  saw the outbound packet; stateful filtering drops it.
- **Turn auto-update off and pin versions.** An auto-update restarts
  `tailscaled`, which triggers a failover. Left on, an HA pair will fail over
  unattended at arbitrary times and the two members will drift onto different
  client versions — the lab ended up with `1.104.5` on one node and a
  `1.107.93` unstable-track build on the other, which is exactly what not to do
  in production. Upgrade one member at a time, deliberately.
- Both nodes need the same prefix advertised **and approved** (or an
  `autoApprovers` ACL entry), or there is no election to mirror.

### ASNs and communities

> **[LAB]** The lab gives the two routers **distinct** ASNs, `65002` and
> `65003`, and each prepends its own. A shared ASN for the pair works equally
> well — the prepend clause just has to name whichever ASN the router actually
> uses. The communities are `65000:100` / `65000:200`, which is the **core's**
> ASN, not the router's. Pick one convention and apply it in all three configs.

### BGP hygiene skipped in the lab

Both lab routers run `no bgp ebgp-requires-policy` with **no inbound filter**.
That is safe there only because the core sends exactly one prefix
(`prefix-list OWN-ONLY out`). Against a real core, add an inbound prefix-list on
each subnet router and remove `no bgp ebgp-requires-policy`. A default route
leaked into a subnet router will black-hole its own tailnet connectivity.

## 10. Testing it

Four core tests, about fifteen minutes, plus a fifth if you enable reverse
health. Run the health check before and after each.

### Health check — run on either node

```bash
. /etc/default/tailscale-frr-primary
echo "role:  $(tailscale status --json | jq -c '{BackendState, PrimaryRoutes: .Self.PrimaryRoutes}')"
echo "frr:   $($VTYSH -c 'show ip route static json' | jq -c 'to_entries|map({(.key): .value[0].tag})|add')"
echo "bgp:   $($VTYSH -c 'show bgp ipv4 unicast summary json' | jq -r --arg p "$CORE_PEER" '.ipv4Unicast.peers[$p].state')"
echo "noise: $(journalctl -u tailscale-frr-primary --since '-5 min' --no-pager | grep -cE 'drifted|verify:') (want 0)"
```

**Healthy** is role and tag agreeing: either `PrimaryRoutes` populated with tag
`100`, or `PrimaryRoutes: null` with tag `200`. Plus `Established` and zero
noise. Exactly one node should be primary.

On the core, `show ip bgp 100.64.0.0/10` should show **two** paths, exactly one
with `localpref 200` and marked best, and the kernel FIB should point at that
path's tunnel:

```bash
docker exec frr vtysh -c 'show ip bgp 100.64.0.0/10'
ip -4 route show 100.64.0.0/10
```

> Always bound journal queries with `--since`. An unbounded
> `journalctl -u tailscale-frr-primary` opens on the oldest entries, which will
> usually be some historical incident, and reads like a live outage.

### Test 1 — graceful failover

```bash
tailscale down        # on the current primary
# ...watch the peer take over...
tailscale up
```

**Expect:** the peer becomes primary and its tag changes 200 → 100 within a few
seconds. On the core, the best path moves with **no window where the prefix is
absent** — it is a preference change, not a route install. Sampling the core's
FIB at 20 Hz during this test showed a single clean transition and no empty
sample.

**Also expect** tailnet→DC traffic to pause for roughly 15 seconds. That is
Tailscale's control-plane election, not the agent, and it is the same for the
BIRD integration. Measure it in your environment and set expectations from your
own number.

### Test 2 — abrupt daemon loss

```bash
systemctl stop tailscaled      # then: systemctl start tailscaled
```

**Expect:** faster than Test 1 on the BGP side. `tailscale0` disappears, FRR
invalidates the static's next hop directly, no polling involved.

### Test 3 — FRR restart (the reconciler test)

```bash
docker restart frr             # or: systemctl restart frr
```

**Expect:** the statics vanish with FRR's running config, and the agent re-adds
them **with the correct tag** within one `INTERVAL`. This is the case that
permanently wedges a trigger-based agent. If the tag comes back wrong, or does
not come back, stop and investigate before going further.

### Test 4 — agent death

```bash
systemctl kill -s KILL tailscale-frr-primary   # then: systemctl start ...
```

**Expect: nothing to happen.** FRR keeps advertising its last tag indefinitely.
This is a known gap, not a bug — see §11. Confirm the behaviour so your
monitoring accounts for it.

### Test 5 — reverse health (only if you enabled it)

**This test has not been run. It is why `REVERSE_HEALTH` ships off.** If you
enable the feature, run this before relying on it.

Enable it on both nodes:

```bash
sed -i 's/^REVERSE_HEALTH=.*/REVERSE_HEALTH=1/' /etc/default/tailscale-frr-primary
systemctl restart tailscale-frr-primary
```

Then break only the BGP session, leaving FRR itself running — that isolates the
signal the feature is meant to key on. On the **current primary** (ASN and peer
shown for `alpha`; use `65003` / `169.254.100.5` on `beta`):

```bash
tailscale debug prefs | jq -c .AdvertiseRoutes     # record the starting point

docker exec frr vtysh -c 'configure terminal' \
                      -c 'router bgp 65002' \
                      -c 'neighbor 169.254.100.1 shutdown'
```

**Expect**, within `PEER_DOWN_POLLS × INTERVAL` (≈6 s at the lab's values):

```
core session down 3x; withdrew routes so control elects the peer
```

and then:

- `tailscale debug prefs | jq .AdvertiseRoutes` on this node becomes empty
- the control plane re-elects the **other** node, whose tag moves 200 → 100
- this node settles as passive in both directions, rather than remaining the
  Tailscale primary while unable to reach the core

Restore it:

```bash
docker exec frr vtysh -c 'configure terminal' \
                      -c 'router bgp 65002' \
                      -c 'no neighbor 169.254.100.1 shutdown'
```

**Expect**, within `PEER_UP_POLLS × INTERVAL` (≈10 s), a
`core session healthy; re-advertising ...` log line and `AdvertiseRoutes`
returning to its original value.

Two things to check specifically, because they are where the feature is most
likely to be weak:

1. **Does the advertisement actually come back?** See §11.4 — the agent assumes
   at startup that it is advertising. If it restarts at any point while
   withdrawn, it will never restore the routes, and the empty value persists in
   Tailscale's prefs across reboots. Confirm with
   `tailscale debug prefs | jq .AdvertiseRoutes` rather than trusting the log.
2. **Second case: FRR itself unreachable.** Stop FRR (`docker stop frr`, or
   `systemctl stop frr`) rather than shutting the neighbour. The agent treats an
   unreadable FRR as "session down" deliberately, so it should also withdraw —
   but via a different code path, and one that depends on your `VTYSH` setting
   failing cleanly rather than hanging.

## 11. Known limitations

Be aware of these before production.

**Untested: reverse health.** `REVERSE_HEALTH` ships disabled because it has had
no validation — see §6 and Test 5. Everything else in this document has been
exercised in the lab. Until that test is run, the "BGP failed over but Tailscale
did not" case has **no automatic mitigation**, and you should monitor each
node's BGP session to its core peer externally and be prepared to intervene.

1. **A dead agent leaves a stale advertisement.** `SIGKILL` or a crash leaves
   FRR advertising whatever it last had. `Restart=always` covers the common
   case, but monitor the unit — a node that is primary in BGP with no agent
   running will not fail over.

2. **No debounce on the role.** Every election change is applied immediately,
   and because FRR has no in-place tag update, each one is a delete plus an add
   in the core's table. A flapping node produces churn. If that matters, add
   hysteresis to the **`--advertise-routes` withdrawal**, not to the tag —
   delaying the tag only makes the two directions disagree for longer.

3. **Multiple prefixes in `LOCAL_ROUTES` can cause split brain.** Tailscale
   elects a primary **per prefix**. `ts_role()` returns `primary` if *any*
   configured prefix matches, so if control elects one node for one prefix and
   the other node for another, **both** report primary, both set tag 100, and
   the core sees two local-pref 200 paths — the one case this design cannot
   tolerate. The lab has a single prefix and never hit it.
   **Use one prefix per HA pair**, or change the match in `ts_role()` to require
   *all* configured prefixes.

4. **Reverse health assumes it starts advertising.** The agent initialises
   `advertising=1`. If it restarts while routes are withdrawn, it believes it is
   already advertising and never restores them — and because
   `tailscale set --advertise-routes=""` persists in prefs, the node stays
   withdrawn across reboots. Until this is fixed, check
   `tailscale debug prefs | jq .AdvertiseRoutes` after any agent restart.

5. **BFD is not enabled.** `bfdd=no` in the lab's `/etc/frr/daemons`, so
   link-failure detection is the BGP hold timer — 9 s with `timers bgp 3 9`.
   With BFD it is roughly 900 ms. Enable it if your core supports it; Azure VPN
   Gateway does not.

6. **The tailnet-side failover floor is Tailscale's election**, around 15
   seconds in the lab. No agent change can improve it — it is a control-plane
   property and applies equally to the BIRD integration. Design your SLOs around
   it.

## 12. Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| `refusing to start: ... not set` | `LOCAL_ROUTES`, `ADVERTISE` or `CORE_PEER` empty — they have no defaults | `grep -E 'LOCAL_ROUTES\|ADVERTISE\|CORE_PEER' /etc/default/tailscale-frr-primary` |
| Both paths at the core show metric 200 and a prepended AS-path | Both nodes think they are passive — `LOCAL_ROUTES` does not match `PrimaryRoutes` exactly | Compare all three values in §6 |
| Fewer than two paths at the core | One node withdrawn or looping | `noise` count in the health check, on **both** nodes |
| Both paths at local-pref 200 | Split brain | Multi-prefix election (§11.3), or a node with a dead agent |
| Journal repeats `verify: ... has tag none, wanted 100` and `FRR drifted to 'down'` every few seconds | The node is advertising **nothing** while reporting a healthy role | This is an outage. Check the `apply_frr()` ordering is delete-then-add |
| Node never becomes primary after recovery | Routes still withdrawn from a previous reverse-health event (§11.4) | `tailscale debug prefs \| jq .AdvertiseRoutes` |
| Agent logs `cannot read FRR static state` | `VTYSH` wrong, or FRR not up yet | Run the `VTYSH` value by hand |
| Core prefers the wrong node | Communities stripped in transit | `show ip bgp 100.64.0.0/10` on the core — are the communities present? |
| Large transfers stall, small pings fine | MTU / missing MSS clamp | §9, MTU |

---

### A note on the ordering in `apply_frr()`

The agent deletes the static and then re-adds it with the new tag, in that
order, in one vtysh transaction. This looks wrong and is not.

FRR keys a static route on **prefix plus next hop** and does not treat the tag
as part of its identity. So `no ip route <prefix> <interface>` matches and
deletes a route carrying *any* tag — including one added microseconds earlier in
the same transaction. Adding first and cleaning up second destroys the route on
every single apply, and the node then advertises nothing while still reporting a
healthy role.

That bug shipped once and was found in the lab on 8 December 2026. Do not "fix"
the ordering. There is no in-place tag update in FRR; a primary↔passive
transition is always a delete and an add.
