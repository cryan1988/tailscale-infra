# Lab validation — 7 December 2026

> **Dated record, not instructions.** This is a log of what happened on a
> specific day. Where it disagrees with [AGENT-GUIDE.md](../AGENT-GUIDE.md),
> the guide is current. Node names here predate the alpha/beta convention; the
> two subnet routers are 172.16.0.28 (alpha) and 172.16.0.23 (beta).

Record of the AWS lab that proved the mechanism in [README.md](../README.md) works
end to end. Everything here was actually run; measured numbers are from logs,
and the gaps are called out as gaps rather than smoothed over.

## Topology as built

```
        VPC A (172.31.16.0/20)                 VPC B (172.16.0.0/24)
                                               advertising 172.20.0.0/16
                                                       + 172.16.0.0/24

   ┌─────────────────────┐   gre1   ┌──────────────────────────┐
   │ A  172.31.31.155    │──────────│ B1  172.16.0.28          │
   │ "surrounding network│ .1 ─ .2  │ Tailscale subnet router  │
   │  router"            │          │ AS 65002  — PRIMARY      │
   │ AS 65000            │   gre2   └──────────────────────────┘
   │ FRR 10.4.5 (docker, │──────────┌──────────────────────────┐
   │  host networking)   │ .5 ─ .6  │ B2  172.16.0.23          │
   └─────────────────────┘          │ Tailscale subnet router  │
                                    │ AS 65003  — STANDBY      │
     169.254.100.0/24 link-local    └──────────────────────────┘
     /30s on the GRE tunnels
```

A is **not** a tailnet node. It reaches VPC B's subnets purely as a BGP/IPsec
(here GRE) client — which is exactly the position a production datacentre
router is in.

## What the lab substituted, and why it does not matter

**GRE instead of IPsec.** The thing under test is: Tailscale elects an active
subnet router → that node injects `100.64.0.0/10` → the upstream router's BGP
follows. None of those three steps touches the tunnel. The tunnel only has to
carry a TCP/179 session, and the tunnels stay **up throughout** — the failure
event is a Tailscale state change, not a tunnel failure.

The one real difference is liveness on peer death: IPsec has DPD, GRE is
stateless and the interface stays up regardless. With `timers 3 9` the BGP hold
timer expires at ~9s, well before DPD at 10/40, so BGP drives failover either
way. That difference only matters for a *host failure* test, which was not run.

State the substitution explicitly in any writeup.

## Build

IPsec was built first and then removed in favour of GRE. Both paths are
recorded because the IPsec findings are independently useful to a client who
runs IPsec.

### GRE tunnels (systemd, all three hosts)

On **A** — two tunnels:

```bash
U=/etc/systemd/system/gre-tunnels.service
echo '[Unit]' > $U
echo 'Description=GRE tunnels to subnet routers' >> $U
echo 'After=network-online.target' >> $U
echo 'Wants=network-online.target' >> $U
echo '' >> $U
echo '[Service]' >> $U
echo 'Type=oneshot' >> $U
echo 'RemainAfterExit=yes' >> $U
echo 'ExecStartPre=-/sbin/ip link del gre1' >> $U
echo 'ExecStartPre=-/sbin/ip link del gre2' >> $U
echo 'ExecStart=/sbin/ip link add gre1 type gre local 172.31.31.155 remote 172.16.0.28 ttl 255' >> $U
echo 'ExecStart=/sbin/ip addr add 169.254.100.1/30 dev gre1' >> $U
echo 'ExecStart=/sbin/ip link set gre1 up mtu 1400' >> $U
echo 'ExecStart=/sbin/ip link add gre2 type gre local 172.31.31.155 remote 172.16.0.23 ttl 255' >> $U
echo 'ExecStart=/sbin/ip addr add 169.254.100.5/30 dev gre2' >> $U
echo 'ExecStart=/sbin/ip link set gre2 up mtu 1400' >> $U
echo 'ExecStop=-/sbin/ip link del gre1' >> $U
echo 'ExecStop=-/sbin/ip link del gre2' >> $U
echo '' >> $U
echo '[Install]' >> $U
echo 'WantedBy=multi-user.target' >> $U
systemctl daemon-reload
systemctl enable --now gre-tunnels
```

On **B1** (`169.254.100.2/30`, local `172.16.0.28`) and **B2**
(`169.254.100.6/30`, local `172.16.0.23`), the same unit with one tunnel, plus
the endpoint pin below:

```bash
ExecStart=/sbin/ip route replace 172.31.31.155/32 via 172.16.0.1 dev ens5
```

### The endpoint pin — do not skip this

**Symptom:** heavy intermittent packet loss cycling at roughly the BGP hold-timer
interval; sessions come up and reset repeatedly.

**Cause:** A advertises `172.31.16.0/20`, which contains A's own tunnel endpoint
`172.31.31.155`. Once B learns that prefix over BGP, it tries to route the GRE
tunnel's *outer* packets into the tunnel the packets are building. Classic
recursion.

**Fix:** a host route for the peer endpoint via the underlay gateway, as above.
libreswan does this automatically via `output-mark` and a dedicated table;
GRE and most other transports need it stated explicitly. The alternative is to
exclude tunnel endpoints from BGP advertisement.

### FRR per node

Pattern on each subnet router (B1, B2), FRR in a container so every `vtysh` is
`docker exec frr vtysh`:

```
ip route 172.20.0.0/16 172.16.0.1
ip prefix-list ADV-OUT seq 10 permit 172.20.0.0/16
ip prefix-list ADV-OUT seq 20 permit 100.64.0.0/10
!
router bgp <65002|65003>
 neighbor 169.254.100.<1|5> remote-as 65000
 address-family ipv4 unicast
  redistribute static
  neighbor 169.254.100.<1|5> prefix-list ADV-OUT out
 exit-address-family
```

On A: AS 65000, two eBGP neighbours, originating `172.31.16.0/20`.

`seq 20 permit 100.64.0.0/10` is the line that lets the injected prefix out.
Without it `redistribute static` picks the route up and the outbound filter
silently drops it — which looks exactly like the injector not working.

### Containerised FRR note

`% Can't open configuration file /etc/frr/vtysh.conf` on every `vtysh` call is
cosmetic. Silence it with `docker exec frr touch /etc/frr/vtysh.conf`.

## The lab injector

Deliberately minimal — the PoC equivalent of
[`tailscale-frr-primary`](tailscale-frr-primary), which is the version to
actually ship. **This is what ran in the lab**, with the `BackendState` gate
already applied; see the two defects below.

Note it caches its last action in `have` rather than reading FRR back, which is
the edge-trigger defect described under "Reconciling the two designs". It was
good enough to measure a failover but should not be copied as-is — both
[AGENT-GUIDE.md](../AGENT-GUIDE.md) and the shipping agent now reconcile
instead.

```bash
#!/bin/bash
PREFIX=100.64.0.0/10
have=unknown
while true; do
  j=$(tailscale status --json 2>/dev/null)
  state=$(echo "$j" | jq -r .BackendState 2>/dev/null)
  n=$(echo "$j" | jq -r ".Self.PrimaryRoutes // [] | length" 2>/dev/null)
  if [ "$state" = "Running" ] && [ "${n:-0}" -gt 0 ]; then want=up; else want=down; fi
  if [ "$want" != "$have" ]; then
    if [ "$want" = up ]; then
      docker exec frr vtysh -c "conf t" -c "ip route $PREFIX tailscale0" -c "end" >/dev/null 2>&1
    else
      docker exec frr vtysh -c "conf t" -c "no ip route $PREFIX tailscale0" -c "end" >/dev/null 2>&1
    fi
    logger -t ts-bgp-inject "primary=$want state=$state routes=${n:-0}"
    have=$want
  fi
  sleep 2
done
```

## Results

### Baseline — asymmetry established

B1 (primary) held the static and advertised it; B2 (standby) did not. A had
exactly one path:

```
100.64.0.0/10 nhid 120 via 169.254.100.2 dev gre1 proto bgp metric 20
```

That asymmetry **is** the mechanism. If both nodes hold the static, the
activeness probe is not discriminating and the test is meaningless.

### Failover B2 → B1, measured

From the injector logs after the `BackendState` fix was in place:

```
16:49:04  B2  primary=down state=Stopped routes=2   → withdraws
16:49:20  B1  primary=up   state=Running routes=2   → injects
```

**~16 seconds** between withdrawal and re-injection.

Essentially all of that is **Tailscale's control-plane election latency**. The
2-second poll contributes at most 2s at each end, and BGP propagation is
negligible — the sessions stay Established throughout and only a route update
crosses them, so the hold timer never enters into it.

### Failover with the three-state agent, measured 8 December 2026

After the cutover in [CUTOVER.md](CUTOVER.md) — `tailscale-frr-primary` on both
members, passive advertising at local-pref 100, primary at 200 — the same clean
`tailscale down` was repeated with a 200ms watcher on A.

```
15:32:20.281  tailscale down on B2 (.23, primary)
15:32:22.219  A still via 169.254.100.6   (B2)
15:32:22.425  A now   via 169.254.100.2   (B1)   <- 2.14s
15:32:37      B1 logs "role: passive -> primary"  <- 16.7s
```

**No sample showed the prefix absent.** The next hop moved in **~2.1 seconds**,
and the control plane's promotion of the standby arrived **14.6 seconds later**
with no effect on A's FIB — B1 was already the selected next hop, and the
tag 200→100 change only raised local-pref on a path A had been using since
15:32:22.4.

Two results, and the second matters more than the first:

1. **The blackhole is gone.** The two-state design left the prefix absent
   everywhere for ~16s. The pre-installed passive path removes that window
   entirely — failover is a best-path recomputation, as designed.
2. **Convergence is no longer gated on Tailscale's election.** It is now bounded
   by the *withdrawal*: one poll interval plus BGP propagation. The ~16s
   election latency still happens, but it is no longer on the data path. 2.1s
   against 16s is an 87% reduction in user-visible convergence.

Caveats on this number: the watcher samples every 206ms, so a sub-200ms gap
cannot be excluded; it is A's kernel FIB, so still control plane only; and it is
a clean `tailscale down`. The abrupt case should behave quite differently —
a stopped daemon produces no withdrawal, so A holds the old path until BGP
notices, which with `timers 3 9` is a ~9s hold-timer expiry rather than a 2s
poll. That case is where the passive path's value is least clear and is the one
most representative of a real node failure.

### Confirmed properties

- The upstream router follows Tailscale's election with no manual intervention.
- Tunnels and BGP sessions stay up for the entire failover. Nothing is torn
  down. Session resets during this test mean something else is wrong.
- FRR only has to run on the subnet routers. The upstream peer can be Cisco,
  Juniper, anything that speaks BGP.

## Three defects found, all worth reporting

### 1. `PrimaryRoutes` persists stale after `tailscale down`

The first test run appeared to do nothing. The cause:

```
$ tailscale status --json | jq '.Self.PrimaryRoutes'   # on a node that is DOWN
[
  "172.16.0.0/24",
  "172.20.0.0/16"
]
```

`tailscale down` stops the node but the daemon keeps the last netmap, so
`.Self.PrimaryRoutes` keeps its stale value. A probe gating on route count alone
sees `want=up` and **never withdraws**. Meanwhile the control plane promotes the
standby, which injects — so both nodes advertise, and A's `PREFER-PRIMARY`
local-pref 200 kept it pinned to the old primary. It looked exactly like
"nothing happened".

**The gate that fixes it** is `BackendState`, which does go to `Stopped`:

```bash
[ "$state" = "Running" ] && [ "${n:-0}" -gt 0 ]
```

The logged evidence is `state=Stopped routes=2` at the moment of withdrawal —
precisely that condition being caught. The AND also covers the harder cases for
free: if `tailscaled` is killed outright the CLI fails, `$j` is empty, `state`
is empty, and the node withdraws. Same for `NeedsLogin` and `NoState`.

The rule: **advertise only when the daemon is `Running` AND the control plane
says this node is primary.** Either condition alone is insufficient —
`PrimaryRoutes` lies when stopped, and `Running` alone says nothing about
election.

[`tailscale-frr-primary`](tailscale-frr-primary) already gates on `BackendState`
(`ts_role()`), so the shipping agent was never exposed to this. The lab hit it
with the deliberately minimal PoC script.

### 2. Transient `Running`-but-not-yet-primary window

```
16:45:08  B1  primary=up   state=Running routes=2
16:45:10  B1  primary=down state=Running routes=0
```

Two seconds after `tailscale up`, the node was Running but the control plane had
not yet decided who was primary. It resolved itself, but a node can
**transiently advertise before being demoted**. That is the argument for a short
debounce — N consecutive consistent readings before acting — in production.

### 3. FRR ignores the tag when deleting a static, so the agent deleted its own route

Found 8 December 2026 during the cutover from the PoC injector to
[`tailscale-frr-primary`](tailscale-frr-primary). Both members looped, two
seconds apart, indefinitely:

```
FRR drifted to 'down' while role is 'primary'; reapplying
verify: 100.64.0.0/10 has tag none, wanted 100
```

`apply_frr()` built a single vtysh transaction that added the new tag first and
cleared the old one second, on the stated assumption that this left the prefix
present throughout:

```
ip route 100.64.0.0/10 tailscale0 tag 100      # add new
no ip route 100.64.0.0/10 tailscale0 tag 200   # clear old
```

**FRR keys a static route on prefix + nexthop. The tag is an attribute, not part
of the identity.** The second command therefore matched the route the first had
just created and deleted it. Every apply left no route at all, `verify_frr()`
reported `tag none`, the reconciler saw drift on the next poll, and it repeated
forever — a hot loop that advertised nothing while looking busy.

Two details made this slower to spot than it should have been:

- `vtysh` returned **no error**. `apply_frr()` logs any output that is not a
  "can't find" message, and there was none, so the add genuinely succeeded. The
  evidence that something was wrong came only from the read-back.
- The untagged `172.20.0.0/16` static kept flowing to the core throughout, so
  BGP sessions, both route-maps and the core's inbound policy all verified
  clean. Only the tagged prefix was affected.

**Fix:** delete unconditionally, then add tagged, in that order:

```
no ip route 100.64.0.0/10 tailscale0
ip route 100.64.0.0/10 tailscale0 tag 100
```

The loop went silent immediately on both members and the core showed the
expected two paths at local-pref 200 and 100.

Note what this costs: the "hitless primary↔passive transition" claimed in the
agent's own header was never actually available. Because the tag is not part of
the route's identity, FRR has no in-place tag update — a role change is a delete
and an add however it is expressed. The window is sub-millisecond and inside one
vtysh transaction, and the *other* member is advertising throughout, so the core
never loses the prefix. But the design note overstated it and has been corrected.

**This is the defect most worth reporting onward.** It is not a Tailscale bug and
not an FRR bug; it is an incorrect assumption about FRR's static-route semantics
that any FRR implementation of this mechanism could make, and it fails in the
worst possible shape — silently advertising nothing while the agent reports a
healthy role.

### Also observed: failover is not pre-emptive

When B1 came back up, Tailscale did **not** fail back. B2 stayed primary and the
route stayed on B2. Tailscale's HA election is non-pre-emptive; failover is
one-way until the current primary goes away. That is Tailscale's behaviour, not
something the FRR side changes, and it belongs in any client writeup.

## A trap in the lab's own config

A had `route-map PREFER-PRIMARY` setting local-pref 200 inbound from B1. For
`100.64.0.0/10` this is not just redundant but **actively masks the result**:
if both nodes ever advertise, A picks B1 regardless of Tailscale's opinion.
Remove it for this test:

```bash
docker exec frr vtysh -c "conf t" -c "router bgp 65000" \
  -c "address-family ipv4 unicast" \
  -c "no neighbor 169.254.100.2 route-map PREFER-PRIMARY in" \
  -c "exit-address-family" -c "end"
```

Generalised for the client: do not apply a static local-preference or weight to
`100.64.0.0/10`. The whole point is that Tailscale's election decides which path
exists. Static preferences on your *other* prefixes are fine.

Note this differs from the design in [README.md](README.md), which deliberately
has the passive advertise at a worse preference as a pre-installed backup. Both
are defensible; they are different trade-offs and should not be mixed by
accident. See "Reconciling the two designs" below.

## Not proven

Honest scope of what the lab establishes.

| Gap | Impact |
| --- | --- |
| ~~**A-side blackhole duration never captured.**~~ **Closed 8 Dec 2026.** | With the three-state agent there is no blackhole: no 200ms sample showed the prefix absent, and the next hop moved in ~2.1s. Not retested against the two-state injector, so the ~16s figure for that design remains inferred from logs rather than observed at A. |
| **Abrupt failure not tested.** Only clean `tailscale down`. `systemctl stop tailscaled` forces Tailscale's own offline detection and will be notably slower. | The more realistic number is missing. |
| **Control plane only.** No traffic was shown following the route. | Real session impact unmeasured. |
| **IPsec not in the final path.** | See the substitution argument above — low risk, but say it rather than let it be assumed. |
| **No debounce, monitoring, or packaging.** | Fine for a PoC, not fine for "support the integration". |

To close the first two:

```bash
# on A, before triggering
while true; do echo "$(date +%T.%3N) $(ip route show 100.64.0.0/10)"; sleep 0.2; done

# on the current primary
date +%T.%3N; tailscale down            # clean
date +%T.%3N; systemctl stop tailscaled # abrupt
```

Then read off: last timestamp showing the old next hop, first showing no route,
first showing the new next hop.

Use `journalctl -f -t ts-bgp-inject` rather than `-u` — it matches the `logger`
tag directly and avoids unit-association noise.

## IPsec findings from the first build

These were produced on the way to the GRE setup and are useful to any client
whose upstream router reaches the subnet routers over IPsec.

**libreswan cannot run two concurrent route-based tunnels with `0.0.0.0/0`
selectors.** It tracks policy ownership by subnet pair and ignores
`ipsec-interface`, so the second tunnel fails with
`cannot install eroute -- it is in use for <first-conn>`. Both tunnels must
carry identical traffic, so no selector arrangement avoids it. **Use strongSwan
on the upstream router** — it keys policies by `if_id` and handles this
natively. The subnet routers, terminating one tunnel each, are unaffected.

This matters directly for an HA pair: the upstream router by definition
terminates a tunnel to both members.

**Tunnel endpoint recursion.** As described under the endpoint pin above.

**libreswan next-hop resolution.** If pluto writes a `scope link` route for the
peer into its dedicated table, the tunnel never passes traffic — it ARPs for an
address that is not on the link. Set `leftnexthop=<gateway>` explicitly rather
than relying on the `%direct` default.

**SNAT direction.** Tailscale masquerades tailnet→LAN, not LAN→tailnet. Without
`iptables -t nat -A POSTROUTING -o tailscale0 -j MASQUERADE` on the subnet
router, the upstream router's packets enter the tailnet with their original
source and are dropped at the far end. This is only relevant when you *want*
SNAT; with `--snat-subnet-routes=false` the ACL approach in
[README.md](README.md) applies instead.

## Reconciling the two designs

This directory now holds two implementations of the same idea, and they differ
on one deliberate point.

| | [`tailscale-frr-primary`](tailscale-frr-primary) (shipping) | Lab injector (PoC) |
| --- | --- | --- |
| States | primary (tag 100) / passive (tag 200) / withdrawn | advertise / withdraw |
| Passive behaviour | advertises at worse preference — pre-installed backup in the core's table, failover is a best-path recomputation | withdraws entirely, matching BIRD |
| `BackendState` gate | yes | yes (after the fix) |
| Heals an FRR restart | yes — reconciles against FRR's real state every poll | **no** — caches its last action in `have` |
| Unreadable `vtysh` | takes no action that poll | assumes success |
| Reverse health check | yes — withdraws `--advertise-routes` if its BGP session to the core is down | no |
| Debounce | no | no |

The shipping agent is strictly more capable and was never exposed to defect 1.
What the lab adds is that the **core mechanism is now confirmed against real
FRR, real Tailscale election, and a real upstream router** — which the shipping
agent's own verification status could not claim.

### The edge-trigger defect

The lab injector compares desired state against a `have` variable holding what
it last pushed. If FRR restarts, the static disappears, `have=up` persists, and
the route is **never re-added** — it stays withdrawn until someone restarts the
script.

That is precisely the failure shape of
[#17462](https://github.com/tailscale/tailscale/issues/17462): a consumer stuck
on a missed edge, recovered only by a restart. Shipping it as the answer to that
bug would have been unfortunate. Polling is more robust than pushing *only* if
it re-derives state rather than caching it.

Fixed 8 Dec 2026 in both the shipping agent (`frr_role()` reads
`show ip route static json` each poll and the loop acts on the difference) and
the runbook's reference script. The shipping agent previously mitigated this
with a timed re-push every `RESYNC_EVERY` polls, which bounded the damage to
~30s but did not eliminate it; that variable is now gone.

The remaining gap in the shipping agent is the debounce for defect 2.

See [AGENT-GUIDE.md](AGENT-GUIDE.md) for the current install and configuration
guide, and [TOPOLOGY.md](TOPOLOGY.md) for the lab diagram and value reference.
