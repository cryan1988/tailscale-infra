# Cutover: `ts-bgp-inject` → `tailscale-frr-primary`

> **Dated record, not instructions.** This is a log of what happened on a
> specific day. Where it disagrees with [AGENT-GUIDE.md](../AGENT-GUIDE.md),
> the guide is current. Node names here predate the alpha/beta convention; the
> two subnet routers are 172.16.0.28 (alpha) and 172.16.0.23 (beta).

Replacing the two-state PoC injector with the three-state shipping agent on the
AWS lab built in [LAB-VALIDATION.md](LAB-VALIDATION.md).

**This changes the design, not just the implementation.** The PoC withdraws on
the standby; the agent advertises from the standby at a worse preference so the
core holds a pre-installed backup path. The core router therefore needs config
it did not need before — specifically an inbound route-map setting
local-preference from community, which is the *opposite* of the "remove
PREFER-PRIMARY" instruction in LAB-VALIDATION.md. Do not leave both in place.

## Lab values

| | B1 | B2 |
|---|---|---|
| Host | `172.16.0.28` | `172.16.0.23` |
| AS | 65002 | 65003 |
| GRE local | `169.254.100.2/30` | `169.254.100.6/30` |
| Core peer (`CORE_PEER`) | `169.254.100.1` | `169.254.100.5` |
| FRR | docker, `docker exec frr vtysh` | same |

Core router **A**: `172.31.31.155`, AS 65000, FRR in docker (host networking).

Both subnet routers advertise `172.16.0.0/24` and `172.20.0.0/16` into the
tailnet.

## Three lab-specific adaptations

**1. `ADVERTISE` is `100.64.0.0/10` only.** `apply_frr()` hardcodes
`ip route $p $TS_IF` — every prefix in `ADVERTISE` gets pointed at `tailscale0`.
In the lab, `172.20.0.0/16` is reachable via the LAN gateway `172.16.0.1`, not
via the tailnet. Putting it in `ADVERTISE` would install a static pointing the
wrong way. Leave its existing hand-configured static alone and give it its own
`TS-ROLE` clause (step 3).

**2. Communities use AS 65000, not the local AS.** The sample config assumes one
shared AS for the pair. The lab members are 65002 and 65003, so a community
built from the local AS would differ per node and the core's community-list
would only match one of them. Use `65000:100` / `65000:200` — the core's AS — on
both members and on A.

**3. `FROM-TS` on A must include `172.16.0.0/24`.** `route-map FROM-TS-RTR`
ends in `deny 99`, so anything not matched by the `FROM-TS` prefix-list is
dropped inbound. A learns `172.16.0.0/24` from the pair over BGP (it is in a
different VPC); omitting it from `FROM-TS` would black-hole the subnet the
moment the route-map is applied.

---

## Step 0 — Preconditions

Both nodes are currently `Stopped` from the last drill. Bring them back and
confirm a genuine HA pair before changing anything:

```bash
tailscale up --advertise-routes=172.16.0.0/24,172.20.0.0/16 --snat-subnet-routes=false
tailscale status --json | jq '{state: .BackendState, primary: .Self.PrimaryRoutes}'
```

Exactly one node must report populated `primary`, the other `null` — with
`BackendState: "Running"` on both. If both are populated you are looking at the
stale-`PrimaryRoutes` artefact; wait for the netmap to settle and re-check.

Silence the containerised-FRR banner at source on both nodes:

```bash
docker exec frr touch /etc/frr/vtysh.conf
```

Record the current state so you can diff after cutover:

```bash
docker exec frr vtysh -c "show running-config" > /root/frr-pre-cutover.conf
docker exec frr vtysh -c "show ip route static"
```

On A:

```bash
docker exec frr vtysh -c "show bgp ipv4 unicast 100.64.0.0/10"
ip route show 100.64.0.0/10
```

## Step 1 — Stop the old injector (both nodes)

```bash
systemctl disable --now ts-bgp-inject
systemctl status ts-bgp-inject --no-pager
```

Remove the untagged static it left behind. This matters: `TS-ROLE` denies
anything untagged, so a leftover untagged `100.64.0.0/10` would sit in the
routing table looking correct while never being redistributed — the exact
"present locally, absent upstream" symptom the `seq 20` note warns about.

```bash
docker exec frr vtysh -c "conf t" -c "no ip route 100.64.0.0/10 tailscale0" -c "end"
docker exec frr vtysh -c "show ip route static"
```

`100.64.0.0/10` must now be absent on **both** nodes. From here until step 5 the
tailnet range is not advertised to A — this is the maintenance window.

## Step 2 — Install the agent (both nodes)

```bash
install -m 0755 tailscale-frr-primary /usr/local/sbin/tailscale-frr-primary
install -m 0644 tailscale-frr-primary.service \
  /etc/systemd/system/tailscale-frr-primary.service
systemctl daemon-reload
```

`/etc/default/tailscale-frr-primary` on **B1** (`172.16.0.28`):

```sh
LOCAL_ROUTES="172.16.0.0/24 172.20.0.0/16"
ADVERTISE="100.64.0.0/10"
CORE_PEER="169.254.100.1"
TS_IF="tailscale0"
VTYSH="docker exec frr vtysh"
TAG_PRIMARY=100
TAG_PASSIVE=200
INTERVAL=2
REVERSE_HEALTH=0
```

On **B2** (`172.16.0.23`), identical except:

```sh
CORE_PEER="169.254.100.5"
```

`LOCAL_ROUTES` must match `--advertise-routes` exactly — `ts_role()` compares
`PrimaryRoutes` against it, and a mismatch means the node can never see itself
as primary.

`REVERSE_HEALTH=0` deliberately. It writes to the Tailscale control plane
(`tailscale set --advertise-routes=`) and fails toward "not established" when
FRR cannot be queried. Commission the route-injection half first, prove it,
then enable the reverse half and test it on its own (step 7).

Do **not** start the service yet.

## Step 3 — FRR config on each subnet router

Replace the plain `redistribute static` with the tag-driven pipeline. On B1
(swap `65002` → `65003` and the neighbour address for B2):

```bash
docker exec frr vtysh -c "conf t" \
  -c "bgp community-list standard TS-PRIMARY seq 5 permit 65000:100" \
  -c "bgp community-list standard TS-PASSIVE seq 5 permit 65000:200" \
  -c "ip prefix-list TS-ORIGINATE seq 5 permit 100.64.0.0/10" \
  -c "ip prefix-list TS-ORIGINATE seq 10 permit 172.20.0.0/16" \
  -c "route-map TS-ROLE permit 10" \
    -c "match tag 100" \
    -c "match ip address prefix-list TS-ORIGINATE" \
    -c "set community 65000:100" \
    -c "set metric 100" \
    -c "exit" \
  -c "route-map TS-ROLE permit 20" \
    -c "match tag 200" \
    -c "match ip address prefix-list TS-ORIGINATE" \
    -c "set community 65000:200" \
    -c "set metric 200" \
    -c "exit" \
  -c "route-map TS-ROLE permit 30" \
    -c "match ip address prefix-list SITE-LAN" \
    -c "exit" \
  -c "route-map TS-ROLE deny 99" \
    -c "exit" \
  -c "ip prefix-list SITE-LAN seq 5 permit 172.20.0.0/16" \
  -c "route-map TS-OUT permit 10" \
    -c "match community TS-PRIMARY" \
    -c "exit" \
  -c "route-map TS-OUT permit 20" \
    -c "match community TS-PASSIVE" \
    -c "set as-path prepend 65002 65002 65002" \
    -c "exit" \
  -c "route-map TS-OUT permit 30" \
    -c "match ip address prefix-list SITE-LAN" \
    -c "exit" \
  -c "route-map TS-OUT deny 99" \
    -c "exit" \
  -c "router bgp 65002" \
    -c "address-family ipv4 unicast" \
      -c "redistribute static route-map TS-ROLE" \
      -c "no neighbor 169.254.100.1 prefix-list ADV-OUT out" \
      -c "neighbor 169.254.100.1 route-map TS-OUT out" \
      -c "neighbor 169.254.100.1 send-community" \
      -c "exit-address-family" \
    -c "exit" \
  -c "end"
```

`TS-ROLE permit 30` and `TS-OUT permit 30` are the lab adaptation from note 1 —
they keep the hand-configured `ip route 172.20.0.0/16 172.16.0.1` flowing after
the `deny 99` clauses are in place. Without them, the agent's prefix works and
`172.20.0.0/16` silently stops being advertised.

`ADV-OUT` is replaced by `TS-OUT`, not layered under it. Leaving both applied is
harmless but makes the next failure confusing to diagnose.

Verify:

```bash
docker exec frr vtysh -c "show route-map TS-ROLE"
docker exec frr vtysh -c "show route-map TS-OUT"
docker exec frr vtysh -c "show bgp ipv4 unicast neighbors 169.254.100.1" | grep -i route-map
```

**Do not `write memory` at any point after the agent is running.** With
`service integrated-vtysh-config` that would persist the tagged static into
`frr.conf`, and the node would come up advertising before Tailscale has elected
it. Write the config out *now*, before step 5, or not at all.

## Step 4 — Core router A

A currently has no inbound policy for these prefixes (PREFER-PRIMARY was removed
for the last drill). Add the community → local-preference mapping:

```bash
docker exec frr vtysh -c "conf t" \
  -c "bgp community-list standard TS-PRIMARY seq 5 permit 65000:100" \
  -c "bgp community-list standard TS-PASSIVE seq 5 permit 65000:200" \
  -c "ip prefix-list FROM-TS seq 5 permit 100.64.0.0/10" \
  -c "ip prefix-list FROM-TS seq 10 permit 172.20.0.0/16" \
  -c "ip prefix-list FROM-TS seq 15 permit 172.16.0.0/24" \
  -c "ip prefix-list FROM-TS seq 20 deny any" \
  -c "route-map FROM-TS-RTR permit 10" \
    -c "match ip address prefix-list FROM-TS" \
    -c "match community TS-PRIMARY" \
    -c "set local-preference 200" \
    -c "exit" \
  -c "route-map FROM-TS-RTR permit 20" \
    -c "match ip address prefix-list FROM-TS" \
    -c "match community TS-PASSIVE" \
    -c "set local-preference 100" \
    -c "exit" \
  -c "route-map FROM-TS-RTR permit 30" \
    -c "match ip address prefix-list FROM-TS" \
    -c "set local-preference 50" \
    -c "exit" \
  -c "route-map FROM-TS-RTR deny 99" \
    -c "exit" \
  -c "router bgp 65000" \
    -c "address-family ipv4 unicast" \
      -c "neighbor 169.254.100.2 route-map FROM-TS-RTR in" \
      -c "neighbor 169.254.100.6 route-map FROM-TS-RTR in" \
      -c "neighbor 169.254.100.2 soft-reconfiguration inbound" \
      -c "neighbor 169.254.100.6 soft-reconfiguration inbound" \
      -c "exit-address-family" \
    -c "exit" \
  -c "end"
```

Clause 30 catches a path with neither community — meaning the agent is not
driving that router — and ranks it below both tagged paths rather than dropping
it. `172.16.0.0/24` arrives untagged from both members and lands there, equally,
which is correct: either node can reach its own subnet.

Then confirm no stale preference is still fighting the design:

```bash
docker exec frr vtysh -c "show running-config" | grep -iE 'prefer-primary|local-pref|maximum-paths'
```

`PREFER-PRIMARY` must be gone from both neighbours. `maximum-paths` must not be
set for ipv4 unicast — with SNAT off and one elected primary, ECMP across the
pair sends half the return traffic to the wrong node.

## Step 5 — Start the agent

Standby first, so a mistake does not disturb the node currently carrying
traffic. On **the node whose `PrimaryRoutes` is `null`**:

```bash
systemctl enable --now tailscale-frr-primary
journalctl -u tailscale-frr-primary -f
```

Expect `role: unset -> passive` and a static with tag 200. Then the primary:

```bash
systemctl enable --now tailscale-frr-primary
journalctl -u tailscale-frr-primary -f
```

Expect `role: unset -> primary` and tag 100.

Note this agent logs to stderr via systemd, not `logger`, so use `-u
tailscale-frr-primary` here — **not** the `-t ts-bgp-inject` form from the old
drill.

## Step 6 — Verify the new steady state

On the primary:

```bash
docker exec frr vtysh -c "show ip route static"          # tag 100
docker exec frr vtysh -c "show bgp ipv4 unicast 100.64.0.0/10"
```

On the standby: the same prefix present with **tag 200**. This is the visible
difference from the old design — under `ts-bgp-inject` the standby had nothing.

On A — the acceptance test for the whole change:

```bash
docker exec frr vtysh -c "show bgp ipv4 unicast 100.64.0.0/10"
```

**Two paths**, best one via the primary's GRE address with local-pref 200, the
other via the standby with local-pref 100. If you see only one path, the passive
half is not working: check `send-community` on the standby and that its static
carries tag 200.

```bash
ip route show 100.64.0.0/10     # single next hop, the primary
```

## Step 7 — Re-run the failover drill

The number worth having. On **A**:

```bash
while true; do echo "$(date +%T.%3N) $(ip route show 100.64.0.0/10)"; sleep 0.2; done
```

On both subnet routers: `journalctl -u tailscale-frr-primary -f`.

On the primary:

```bash
date +%T.%3N; tailscale down
```

Read off the three timestamps as before — but the one that matters now is
**whether there is ever a line with no route at all.** Under the old design
there was a ~16s window; the whole point of the passive path is that the
prefix stays in A's table throughout and failover is a best-path
recomputation. If the gap is gone, that is the headline result.

Then the abrupt case, still unmeasured:

```bash
date +%T.%3N; systemctl stop tailscaled
```

Restore with `tailscale up` — and remember the election is not pre-emptive, so
the route will not move back.

Once that passes, enable the reverse half on both nodes and test it separately:

```bash
sed -i 's/^REVERSE_HEALTH=0/REVERSE_HEALTH=1/' /etc/default/tailscale-frr-primary
systemctl restart tailscale-frr-primary
```

Test by breaking only BGP, leaving Tailscale healthy — on the primary:

```bash
docker exec frr vtysh -c "conf t" -c "router bgp <ASN>" \
  -c "neighbor <CORE_PEER> shutdown" -c "end"
```

Expect: `core session down 3x; withdrew routes so control elects the peer`, then
the other node becoming primary. Undo with `no neighbor <CORE_PEER> shutdown`
and expect re-advertisement after `PEER_UP_POLLS`.

## Rollback

```bash
systemctl disable --now tailscale-frr-primary
docker exec frr vtysh -c "conf t" \
  -c "no ip route 100.64.0.0/10 tailscale0 tag 100" \
  -c "no ip route 100.64.0.0/10 tailscale0 tag 200" \
  -c "router bgp <ASN>" -c "address-family ipv4 unicast" \
    -c "redistribute static" \
    -c "no neighbor <CORE_PEER> route-map TS-OUT out" \
    -c "neighbor <CORE_PEER> prefix-list ADV-OUT out" \
    -c "exit-address-family" -c "exit" -c "end"
systemctl enable --now ts-bgp-inject
```

On A, remove the inbound route-map from both neighbours:

```bash
docker exec frr vtysh -c "conf t" -c "router bgp 65000" \
  -c "address-family ipv4 unicast" \
  -c "no neighbor 169.254.100.2 route-map FROM-TS-RTR in" \
  -c "no neighbor 169.254.100.6 route-map FROM-TS-RTR in" \
  -c "exit-address-family" -c "end"
```

`/root/frr-pre-cutover.conf` from step 0 is the reference for anything missed.

## Defect found during this cutover — already fixed

`apply_frr()` originally added the new tag before clearing the old one. FRR keys
statics on prefix + nexthop and ignores the tag when deleting, so the cleanup
deleted the route the add had just created, and both members hot-looped
advertising nothing. The order is now delete-then-add. Full write-up as defect 3
in [LAB-VALIDATION.md](LAB-VALIDATION.md).

If you are deploying from a copy of `tailscale-frr-primary` dated before
8 Dec 2026, apply this first — the symptom is `verify: <prefix> has tag none`
repeating every `INTERVAL` seconds.

## Known gap carried over

`tailscale-frr-primary` still has **no debounce on the role** — only on the
reverse-health half (`PEER_DOWN_POLLS` / `PEER_UP_POLLS`). Defect 2 in
LAB-VALIDATION.md (transient `Running`/`routes=0` after `tailscale up`) will
therefore still produce a brief `primary -> passive -> primary` flap. With the
three-state design that is a local-preference wobble rather than a withdrawal,
so it is much less harmful than it was — but it is a known difference from
invariant 5 in [PLATFORM-INTEGRATION.md](PLATFORM-INTEGRATION.md), and worth
watching for in the step 7 logs.
