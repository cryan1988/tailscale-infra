# TESTS.md -- lab test plan for the three unmeasured numbers

Written 9 Dec 2026, against the live us-west-2 lab after confirming it healthy
(see "Verified state" below). Every test here is runnable **without a lab-tailnet
client** -- all observation happens on A (the core) or locally on the routers.
Tests that need a tailnet node are listed at the end as deferred.

FRR runs in Docker (`quay.io/frrouting/frr:10.4.5`, container name `frr`,
`NetworkMode=host`, caps `NET_ADMIN NET_RAW SYS_ADMIN`). Because it is on the
host network namespace it installs into the **host kernel FIB**, which is why the
fast-path sampling below uses `ip route` rather than vtysh.

---

## Topology (confirmed 9 Dec 2026 13:21 UTC)

| | A (DC core) | `.28` | `.23` |
|---|---|---|---|
| Address | `172.31.31.155` | `172.16.0.28/27` | `172.16.0.23/27` |
| AS | 65000 | 65002 | 65003 |
| GRE (own side) | `gre1` `169.254.100.1` -> `.28`<br>`gre2` `169.254.100.5` -> `.23` | `gre1` `169.254.100.2` | `gre1` `169.254.100.6` |
| `CORE_PEER` | n/a | `169.254.100.1` | `169.254.100.5` |
| Tailnet IP | none | `100.68.42.111` | `100.66.105.20` |
| Static label | n/a | `...-us-west-2-primary` | `...-us-west-2-failover` |

Labels are static and roles are elected, so they routinely disagree -- never
infer the role from the hostname.

Agent config, identical on both routers:

```
LOCAL_ROUTES="172.31.16.0/20"     # must equal a .Self.PrimaryRoutes entry CHARACTER FOR CHARACTER
ADVERTISE="100.64.0.0/10"
TS_IF="tailscale0"
VTYSH="docker exec frr vtysh"
INTERVAL=2  PEER_DOWN_POLLS=3  PEER_UP_POLLS=5  REVERSE_HEALTH=1
```

Communities in the lab are `65000:100` (primary) / `65000:200` (passive) -- the
*core's* AS, not the router's. The passive prepends its own ASN three times.

Other addresses: tailnet `tail495209.ts.net`; test host without Tailscale
`172.31.16.190`; A's loopback stand-in for tailnet-reachability tests
`172.31.31.200` (A's own `.155` is unreachable from the tailnet because both
routers pin `172.31.31.155/32` to the underlay so GRE does not route its own
outer packets).

### Verified state, 9 Dec 2026 13:21 UTC

`.23` primary (`PrimaryRoutes=["172.31.16.0/20"]`, tag 100, metric 100,
community 65000:100, AS-path `65003`), `.28` passive (`PrimaryRoutes=null`,
tag 200, metric 200, community 65000:200, AS-path `65002 65002 65002 65002`).
A holds both paths, `.23` best on local-pref 200. Statics `installed:true`,
nexthop `tailscale0` `active:true`. Agents quiet since 12:18. `bfdd` NOT running.

---

## Step 0 -- health gate

Run before and after every test, on **either router**. The whole point is the
pairing of role and tag: they must agree.

```bash
{
. /etc/default/tailscale-frr-primary
echo "== $(hostname) $(date -Is)"
echo "agent:   $(systemctl is-active tailscale-frr-primary), up since $(systemctl show -p ActiveEnterTimestamp --value tailscale-frr-primary)"
echo "noise:   $(journalctl -u tailscale-frr-primary --since '-5 min' --no-pager | grep -cE 'drifted|verify:') lines in last 5 min (want 0)"
echo "ts role: $(tailscale status --json | jq -c '{BackendState, PrimaryRoutes: .Self.PrimaryRoutes}')"
echo "frr:     $(docker exec frr vtysh -c 'show ip route static json' | jq -c 'to_entries|map({(.key): {tag: .value[0].tag, installed: .value[0].installed, nh: .value[0].nexthops[0].active}})|add')"
echo "bgp:     $(docker exec frr vtysh -c 'show bgp ipv4 unicast summary json' | jq -r --arg p "$CORE_PEER" '.ipv4Unicast.peers[$p].state')"
} 2>&1
```

Healthy: `active`, **noise 0**, `Established`, `installed:true`, `nh:true`, and
either `PrimaryRoutes:["172.31.16.0/20"]` + `tag:100`, or `PrimaryRoutes:null` +
`tag:200`.

And on **A**:

```bash
docker exec frr vtysh -c 'show ip bgp 100.64.0.0/10'
ip -4 route show 100.64.0.0/10
```

Healthy: two paths, exactly one `localpref 200 ... best`, the other
`localpref 100`, kernel FIB pointing at the best path's GRE interface.

### Failure signatures

| Seen on A | Meaning |
|---|---|
| Both paths metric 200 + triple prepend | both nodes passive -- defect 4, `LOCAL_ROUTES` != `PrimaryRoutes` |
| Fewer than 2 paths | a node withdrawn or hot-looping -- check `noise` on both |
| Both paths `localpref 200` | split brain; the case SNAT-off cannot tolerate |

Hot-loop signature in the journal (defect 3) -- this is an **outage**, the node
advertises nothing while reporting a healthy role:

```
verify: 100.64.0.0/10 has tag none, wanted 100
FRR drifted to 'down' while role is 'primary'; reapplying
```

---

## Phase 1 -- observers on A

Start all four before each test in Phase 2, and keep the logs.

**A1 -- event-driven, exact timestamps:**
```bash
ip -ts monitor route | grep --line-buffered '100.64.0.0/10'
```

**A2 -- FIB gap sampler, 20 Hz (~2 ms/sample). Blank second field = blackhole:**
```bash
while :; do
  printf '%s %s\n' "$(date +%s.%3N)" "$(ip -4 route show 100.64.0.0/10 | tr '\n' ' ' | tr -s ' ')"
  sleep 0.05
done | tee /tmp/gap-$(date +%s).log
```

**A3 -- control-plane view, 1 Hz:**
```bash
while :; do
  echo "=== $(date +%s.%3N)"
  docker exec frr vtysh -c 'show ip bgp 100.64.0.0/10' 2>&1 | grep -E 'metric|localpref|best|169.254'
  sleep 1
done | tee /tmp/bgp-$(date +%s).log
```

**A4 -- data plane. Ping the tailnet IP of the node you are NOT failing:**
```bash
ping -i 0.2 -W 1 100.68.42.111   # .28, when failing .23
ping -i 0.2 -W 1 100.66.105.20   # .23, when failing .28
```

FRR's own logs are `docker logs -f frr`, not `journalctl -u frr`.

---

## Phase 2 -- the four failover tests

One at a time. Note wall-clock on each trigger, let the lab settle 60 s between
tests, and re-run Step 0 before the next one. Current primary is `.23`, so A
reaches it over `gre2`; `gre1` goes to `.28`. Swap if the role has moved.

### 2a -- graceful failover (open item: blackhole duration)

On the current primary:
```bash
tailscale down        # wait for the peer to take over
tailscale up          # restore
```

Expect **zero blank samples** in the A2 log -- the passive path is already in A's
table, so this should be a best-path recomputation, not a route install. Any
blank window is the number we have been missing and the one that matters
commercially. Also record how long A keeps pointing at the old primary after the
role actually changed. Detection here is `INTERVAL x PEER_DOWN_POLLS` ~ 6 s plus
Tailscale re-election; BFD is irrelevant to this case.

### 2b -- abrupt daemon loss (open item: abrupt-failure number)

```bash
systemctl stop tailscaled     # then: systemctl start tailscaled
```

Expect **faster** than 2a: `tailscale0` disappears, zebra invalidates the
statics' nexthop directly, no polling involved. Note `.Self.PrimaryRoutes` stays
populated after `tailscale down`, which is why `ts_role()` ANDs it with
`BackendState == Running` -- this test exercises the other half of that.

### 2c -- agent death

```bash
systemctl kill -s KILL tailscale-frr-primary    # then: systemctl start ...
```

Expect **no failover at all** -- nothing withdraws, FRR keeps advertising tag 100
indefinitely. Confirm and record it; it is a real gap and belongs in the runbook.

### 2d -- link loss / node death equivalent

On **A**, not the router:
```bash
ip link set gre2 down    # gre2 -> .23, gre1 -> .28; pick the current primary's
sleep 15
ip link set gre2 up
```

Expect BGP hold-timer detection, ~9 s (`timers bgp 3 9`), because `bfdd` is not
running.

---

## Phase 3 -- repeat 2d with BFD

```bash
# on A and both routers
systemctl start bfdd    # or restart the container with bfdd enabled in daemons
docker exec frr vtysh -c 'show bfd peers brief'
```

Re-run 2d. The 9 s vs ~900 ms pair is the BFD argument for Vodafone. Confirm the
configured intervals first: `docker exec frr vtysh -c 'show running-config' | grep -A6 '^bfd'`.

---

## Phase 4 -- robustness

**4a -- FRR restart under a running agent (defect-3 regression):**
```bash
docker restart frr      # on the primary
```
The statics vanish with the container's config; the reconciler must re-add them
within one `INTERVAL`, **with the correct tag**. Watch A. This is the failure
shape that an edge-triggered agent (and tailscale/tailscale#17462) gets stuck on.

**4b -- role flap / missing debounce:**
```bash
for i in 1 2 3; do tailscale down; sleep 3; tailscale up; sleep 8; done
```
There is no debounce on the role itself, so expect every flap to become a
delete-then-add in A's table. Count the churn -- that decides whether the
debounce ships before hand-over.

**4c -- reverse health:**
```bash
docker stop frr; sleep 15; docker start frr     # on the primary
```
Expect the agent to withdraw its `--advertise-routes` after `PEER_DOWN_POLLS`, so
control elects the peer rather than the tailnet and the site disagreeing about
who is primary. Verify with `tailscale status --json | jq .Self.AllowedIPs` on
both nodes.

---

## Record per test

- the `ip -ts monitor` lines
- ~30 samples of the A2 gap log either side of the transition, plus the count of blank samples
- the A3 control-plane log around the transition
- the ping summary (loss count, max gap)
- `journalctl -u tailscale-frr-primary --since '-3 min'` from **both** routers
- Step 0 output before and after

---

## Deferred -- needs a lab-tailnet node

Cannot be done from a host on another tailnet; switching tailnets kills the
working session.

- End-to-end reachability to `172.31.16.0/20` from a tailnet client
- Return-path symmetry with `--snat-subnet-routes=false`
- Blackhole measured from the tailnet side rather than from A
- Re-confirming the wider-prefix blackhole (`LOCAL_ROUTES=172.31.0.0/16` vs BGP's `/20`)

---

## Repo vs deployed divergences (fix before client hand-over)

1. **The deployed agent is not the repo agent.** Deployed
   `/usr/local/sbin/tailscale-frr-primary` is md5 `1a0ad2f5fd9d84c1ddf007ef166d5a5d`
   with the ordering lines at 125/129; the repo copy is
   `c765928c97dfb4d4e128bfcdd5e23c32` with them at 132/133. Both have the
   delete-before-add fix, but the validated code is on the nodes, not in the
   hand-over material. Reconcile with `sed -n '105,150p' /usr/local/sbin/tailscale-frr-primary`.
2. **`frr.conf.ts-rtr-a1` lines 27-29 are wrong.** They still claim re-issuing
   `ip route <p> tailscale0 tag <n>` updates the tag in place and is hitless.
   Defect 3 disproved exactly that; the agent's own comment now says the
   opposite. FRR has no in-place tag update, so primary<->passive is always a
   delete plus an add.
3. **Documented communities do not match the lab.** The reference config uses
   `64512:100`/`64512:200` and prepends `64512`; the lab correctly uses
   `65000:100`/`65000:200` with each router prepending its own ASN. The repo
   config would mislead anyone deploying with per-router ASNs.
4. **`tailscale-frr-primary.env` carries none of the Docker reality** -- no
   `VTYSH="docker exec frr vtysh"`, and placeholder `10.10.x` values throughout.
5. **`tailscale-frr-primary.service` has `After=frr.service`**, which does not
   exist when FRR is a container. Should be `After=docker.service` plus a
   readiness wait, or the agent races the container on boot.
