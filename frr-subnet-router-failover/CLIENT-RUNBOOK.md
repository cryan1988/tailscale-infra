# Tailscale HA subnet router failover with FRR

A hand-over document for an environment that already has working IPsec + BGP
between an upstream router and a pair of Tailscale subnet routers. Lab-specific
scaffolding is kept out; see [LAB-VALIDATION.md](LAB-VALIDATION.md) for how this
was proven.

## Background

Tailscale supports high-availability subnet routers: two or more nodes advertise
the same routes, and the control plane elects one as **primary**. Traffic from
the tailnet toward those subnets goes to whichever node is currently primary.

This creates a return-path problem when `--snat-subnet-routes=false`. With SNAT
disabled, hosts on the local subnet see the original `100.x` Tailscale source
address and must route replies back toward `100.64.0.0/10` themselves. If those
replies go to the standby subnet router instead of the active one, they are
dropped — either by reverse-path filtering, or simply because the standby has no
matching session state.

Tailscale's answer is for the **active** subnet router to announce
`100.64.0.0/10` into your routing protocol, and withdraw it when it stops being
active. The surrounding network then always sends tailnet-destined return
traffic to the correct node.

This is natively supported **for BIRD only**, via `tailscaled --bird-socket`.
There is no FRR equivalent. This document describes how to reproduce the
behaviour on FRR and how to validate it.

> **If you run with SNAT enabled (the default), you do not need this.** Return
> traffic is already addressed to the subnet router's own LAN address and
> follows the forward path automatically.

## Mechanism

| BIRD (native) | FRR (this approach) |
|---|---|
| `tailscaled` pushes route over BIRD control socket | poll `tailscale status --json` for `.BackendState` and `.Self.PrimaryRoutes` |
| BIRD receives injected `100.64.0.0/10` | add/remove `ip route 100.64.0.0/10 tailscale0` in FRR |
| BIRD exports to BGP peers | `redistribute static` plus an outbound prefix-list |

`.Self.PrimaryRoutes` is populated on the node Tailscale has elected active and
empty on the standby. A small daemon polls it and adds or removes the static
accordingly. Because only the active node holds the static, only it advertises
the prefix.

In one sentence:

> A systemd poller on each HA subnet router watches Tailscale's primary election
> via `tailscale status --json` and adds or withdraws a `100.64.0.0/10` static
> route in FRR accordingly, which `redistribute static` announces over BGP — so
> the upstream router always sends tailnet return traffic to whichever subnet
> router is currently active.

## Prerequisites

On each subnet router:

- Two or more nodes advertising **identical** route sets, all approved
- A working BGP session from each to the upstream router
- `jq` installed
- `tailscale0` present and advertisement already functioning

Confirm the HA pair is genuine before proceeding. On each node:

```bash
tailscale debug prefs | grep -A6 -i advertiseroutes
tailscale status --json | jq '.Self.PrimaryRoutes'
```

The advertised route lists must match **exactly**. `PrimaryRoutes` must be
populated on exactly one node and `null` on the other. If it is null on both, or
populated on both, Tailscale is not treating them as an HA pair and there is
nothing to fail over — resolve that first.

Also confirm `autoApprovers` covers the advertised CIDRs for **both** members.
An unapproved route on the standby means it can never be elected primary, and
your failover silently has nowhere to go — which you only discover during a
failure.

## Step 1 — FRR configuration on each subnet router

Add an outbound prefix-list permitting the injected prefix alongside whatever
you already advertise, and enable static redistribution.

```
ip prefix-list ADV-OUT seq 10 permit <YOUR_EXISTING_PREFIX>
ip prefix-list ADV-OUT seq 20 permit 100.64.0.0/10
!
router bgp <SR_ASN>
 address-family ipv4 unicast
  redistribute static
  neighbor <UPSTREAM_PEER> prefix-list ADV-OUT out
 exit-address-family
```

Apply on both nodes with their respective ASNs. The prefix-list matters —
without it, `redistribute static` will also export any unrelated statics on the
box. Omitting `seq 20` is the most common reason the mechanism appears not to
work: the static is installed, redistributed, and then silently filtered.

**If your BGP session lives in a VRF**, both lines change:

```
ip route 100.64.0.0/10 tailscale0 vrf <NAME>
router bgp <SR_ASN> vrf <NAME>
```

and `tailscale0` has to be reachable from that VRF — either enslaved to it or
with route leaking. `tailscaled` does not know about VRFs and will keep managing
its table 52 in the default VRF, so this needs designing rather than assuming.

## Step 2 — Install the injector

On **each** subnet router, create `/usr/local/sbin/ts-bgp-inject`:

```bash
#!/bin/bash
PREFIX=100.64.0.0/10
VTYSH="vtysh"            # containerised FRR: VTYSH="docker exec frr vtysh"
reported=""

while true; do
  # --- desired state, from Tailscale ---------------------------------
  j=$(tailscale status --json 2>/dev/null)
  state=$(echo "$j" | jq -r .BackendState 2>/dev/null)
  n=$(echo "$j" | jq -r ".Self.PrimaryRoutes // [] | length" 2>/dev/null)
  if [ "$state" = "Running" ] && [ "${n:-0}" -gt 0 ]; then want=up; else want=down; fi

  # --- actual state, read back from FRR every tick -------------------
  # Strip any banner before the JSON. Containerised FRR emits
  # "% Can't open configuration file /etc/frr/vtysh.conf ..." on every call,
  # and whether that is stdout or stderr varies by build.
  actual=$($VTYSH -c "show ip route static json" 2>/dev/null | sed -n '/{/,$p')
  if ! echo "$actual" | jq -e . >/dev/null 2>&1; then
    logger -t ts-bgp-inject "cannot parse FRR state; no action this poll"
    sleep 2; continue
  fi
  if echo "$actual" | jq -e --arg p "$PREFIX" 'has($p)' >/dev/null 2>&1; then
    have=up
  else
    have=down
  fi

  # --- act only on a real difference ---------------------------------
  if [ "$want" != "$have" ]; then
    if [ "$want" = up ]; then
      $VTYSH -c "conf t" -c "ip route $PREFIX tailscale0" -c "end" >/dev/null 2>&1
    else
      $VTYSH -c "conf t" -c "no ip route $PREFIX tailscale0" -c "end" >/dev/null 2>&1
    fi
  fi

  # --- log on role transitions only, so the journal stays readable ---
  if [ "$want" != "$reported" ]; then
    logger -t ts-bgp-inject "primary=$want state=$state routes=${n:-0} frr=$have"
    reported=$want
  fi

  sleep 2
done
```

```bash
chmod +x /usr/local/sbin/ts-bgp-inject
```

If FRR runs in a container, set `VTYSH="docker exec <container> vtysh"` at the
top, and run this once per node:

```bash
docker exec <container> touch /etc/frr/vtysh.conf
```

Without it, every `vtysh` call prints `% Can't open configuration file
/etc/frr/vtysh.conf ...` ahead of its output. On some builds that goes to
stdout, where it corrupts the JSON this script parses — a read that returns
"no routes" when it means "could not read" will re-add the static on every
pass. The `sed -n '/{/,$p'` plus the `jq -e .` validation above defend against
it regardless, but fixing it at source is one command.

> **Read FRR's state, do not remember your own.** Each pass compares what
> Tailscale wants against what FRR is actually advertising. An earlier version
> of this script cached its last action in a variable — which means that if FRR
> restarts, the static vanishes, the cached value still says "advertising", and
> the route never comes back until someone restarts the script. That is the same
> failure shape as [#17462](https://github.com/tailscale/tailscale/issues/17462):
> a consumer stuck on a missed edge. Polling is only more robust than pushing if
> it re-derives state rather than caching it.
>
> Note also what happens when `vtysh` cannot be read: the script does
> **nothing** that pass. Treating an unreadable FRR as "the route is absent"
> would fire add commands at a daemon that is merely busy or restarting.

> **The `BackendState` gate is not optional.** `tailscale down` stops the node
> but leaves `.Self.PrimaryRoutes` populated with its last known value, so a
> probe that checks only the route count never withdraws. `BackendState` does go
> to `Stopped`. This was observed directly in testing — see
> [LAB-VALIDATION.md](LAB-VALIDATION.md). The AND also covers `NeedsLogin`,
> `NoState`, and the CLI failing outright, all of which correctly yield
> `want=down`.

`/etc/systemd/system/ts-bgp-inject.service`:

```ini
[Unit]
Description=Inject 100.64.0.0/10 into FRR while Tailscale primary
After=tailscaled.service frr.service

[Service]
ExecStart=/usr/local/sbin/ts-bgp-inject
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload
systemctl enable --now ts-bgp-inject
journalctl -u ts-bgp-inject -n 5 --no-pager
```

For a production deployment, prefer
[`tailscale-frr-primary`](tailscale-frr-primary) in this directory over the
script above — it adds read-back verification, self-healing after an FRR
restart, and a reverse health check. See "Hardening" below.

## Step 3 — Upstream router

No special configuration is required beyond accepting the prefix. If you filter
inbound routes from the subnet routers, permit `100.64.0.0/10`:

```
ip prefix-list FROM-SR seq 10 permit 100.64.0.0/10
```

Do **not** apply a local-preference or weight that statically favours one subnet
router for this prefix. The whole point is that Tailscale's election decides
which path exists; a static preference would either be redundant or actively
fight it. Static preferences on your *other* prefixes are fine.

The upstream router does not need to run FRR. Any BGP speaker will do.

## Step 4 — Validate the baseline

On the active subnet router:

```bash
vtysh -c "show ip route static"
```

`100.64.0.0/10 via tailscale0` should be present. On the standby it should be
**absent**. That asymmetry is the whole mechanism — if both nodes have it, the
activeness probe is not discriminating and any failover test is meaningless.

On the upstream router:

```bash
vtysh -c "show bgp ipv4 unicast 100.64.0.0/10"
ip route show 100.64.0.0/10
```

Exactly one path, pointing at the active subnet router.

## Step 5 — Failover test

On the upstream router, start a timestamped watcher. This reads the kernel table
rather than querying BGP, so it is cheap enough to poll frequently:

```bash
while true; do echo "$(date +%T.%3N) $(ip route show 100.64.0.0/10)"; sleep 0.2; done
```

On both subnet routers:

```bash
journalctl -f -t ts-bgp-inject
```

(`-t` matches the `logger` tag directly and avoids unit-association noise.)

**Test 1 — clean failover.** On the active node:

```bash
date +%T.%3N; tailscale down
```

Expected: that node logs `primary=down state=Stopped`, withdraws; Tailscale
promotes the standby; the standby logs `primary=up state=Running routes=N` and
injects; the upstream next hop moves.

Record three timestamps from the watcher:

- last showing the **old** next hop
- first showing **no route at all** — this gap is the actual blackhole duration
- first showing the **new** next hop

Restore with `tailscale up`.

> Tailscale's election is **not pre-emptive**. The original node will not take
> primary back when it returns; the route stays where it is until the current
> primary goes away. Expect this rather than treating it as a fault.

**Test 2 — abrupt failure.** On the active node:

```bash
date +%T.%3N; systemctl stop tailscaled
```

`tailscale down` is a clean logout and the control plane re-elects quickly. A
stopped daemon forces Tailscale to rely on its own offline detection, which is
slower and more representative of a node failure. The gap between the two
results is the number worth reporting.

**Test 3 — data plane.** With the watcher running, send sustained traffic from a
host on the local subnet to a tailnet address and measure the actual outage, not
just control-plane convergence:

```bash
ping -i 0.2 -I <LOCAL_HOST_ADDR> <TAILNET_PEER_100_X>
```

## Expected results

Total failover time is Tailscale's election latency plus the poll interval plus
BGP propagation. BGP propagation is negligible here: the sessions stay
Established throughout and only a route update crosses them, so the hold timer
never enters into it.

Measured in our lab on a clean `tailscale down`: **~16 seconds** from withdrawal
to re-injection, essentially all of it control-plane election latency rather
than anything in FRR.

This is an important property to verify in your environment — **the tunnels and
BGP sessions to both subnet routers remain up for the entire failover.** Nothing
is torn down. If you observe session resets during the test, something else is
wrong.

## Hardening before production

The script above is a reference implementation. It already reconciles against
FRR's real state and handles an unreadable `vtysh`. Four things remain before it
carries production traffic.

**Debounce.** A node can transiently report `Running` with `routes=0`, or
briefly believe it is primary, in the seconds after `tailscale up`. We observed
`primary=up` followed two seconds later by `primary=down state=Running
routes=0`. Require two or three consecutive consistent readings before acting.

**Never `write memory` the injected static.** It must not survive a reboot, or a
node comes up advertising before Tailscale has elected it.

**Handle `vtysh` write failure.** The read path is covered above; the write path
is not. If an add or remove fails, the next reconcile will retry it
automatically — but log the failure rather than discarding it, or a persistently
broken FRR looks identical to a healthy one.

**Monitor for both broken states.** Alert on *neither* node advertising and on
*both* advertising. Neither is visible from an individual subnet router.

Optional, and an advantage the native BIRD integration cannot offer: **the
prefix list is yours to choose.** BIRD hardcodes `100.64.0.0/10`. If your tailnet
is partitioned via IP pools, you can inject the specific `/16`s per zone instead
and let the upstream router apply per-zone policy. The same applies to IPv6 —
`fd7a:115c:a1e0::/48` with a matching `ipv6 prefix-list` and
`address-family ipv6 unicast` block — which the BIRD integration has no story
for at all.

## Known issues in IPsec environments

Three things that are easy to hit when the upstream router reaches the subnet
routers over IPsec.

**libreswan cannot run two concurrent route-based tunnels with `0.0.0.0/0`
selectors.** It tracks policy ownership by subnet pair and ignores
`ipsec-interface`, so the second tunnel fails with
`cannot install eroute -- it is in use for <first-conn>`. Since both tunnels
must carry identical traffic, no selector arrangement avoids it. Use
**strongSwan** on the upstream router, which keys policies by `if_id` and
handles this natively. The subnet routers, terminating one tunnel each, are
unaffected. This matters directly for an HA pair, where the upstream router by
definition terminates a tunnel to both members.

**Tunnel endpoint recursion.** If the upstream router advertises a prefix
containing its own tunnel endpoint address, each subnet router will try to route
the tunnel's outer packets into the tunnel itself. Symptoms are heavy
intermittent packet loss cycling at roughly your BGP hold-timer interval.
libreswan handles this automatically via `output-mark` and a dedicated routing
table; other transports need an explicit host route for the peer endpoint via
the underlay. Exclude tunnel endpoints from BGP advertisement, or pin them:

```bash
ip route replace <PEER_ENDPOINT>/32 via <UNDERLAY_GATEWAY> dev <UNDERLAY_IF>
```

**libreswan next-hop resolution.** If pluto writes a `scope link` route for the
peer into its dedicated table, the tunnel will never pass traffic — it ARPs for
an address that is not on the link. Set `leftnexthop=<gateway>` explicitly
rather than relying on the `%direct` default.

## Operational notes

**Poll interval.** The 2-second `sleep` is latency the BIRD integration does not
have, since `tailscaled` pushes on state change. Reduce to 1 second if you need
tighter convergence; below that, the `tailscale status --json` call starts to
dominate. Note the convergence floor is Tailscale's election latency anyway, so
this mostly affects the clean-shutdown case.

**Route table interaction.** Adding `100.64.0.0/10` to the main table on the
subnet router is safe. Tailscale's own table 52 is consulted first via its
`ip rule` set, so per-peer `/32`s continue to take precedence. The main-table
copy exists to be advertised, not to forward.

**`--accept-routes` is not required** for this mechanism. A Tailscale node
always has routes to peer `100.x` addresses as `/32`s in table 52. You only need
`--accept-routes` if the subnet routers must reach **non-tailnet CIDRs
advertised by some other subnet router**. If you do enable it on an HA pair that
advertises overlapping prefixes, scope what each node accepts — otherwise each
accepts the other's advertisement of the same CIDRs, which is a route loop.

**Failure mode of the injector itself.** If `tailscaled` is stopped but FRR
keeps running, the script withdraws — correct. If the *script* dies, the last
state persists; `Restart=always` covers this, but monitor the unit.
