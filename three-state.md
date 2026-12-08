# How to make BGP follow Tailscale subnet router failover, with FRR — without a blackhole

A practical guide. Roughly an hour to install, plus a failover test.

This is the three-state version. The simpler two-state version is in
[HOWTO.md](HOWTO.md); the difference, and how to choose, is below.

## What this does and why you need it

You have two Tailscale subnet routers in an HA pair. Tailscale elects one as
**primary** and sends all tailnet traffic to it. If that node fails, Tailscale
promotes the other one.

Your datacentre router does not know any of this happened, so it keeps sending
return traffic to the node that is no longer primary, and the traffic is
dropped.

This guide installs a service on each subnet router that watches Tailscale's
election and announces the Tailscale address range (`100.64.0.0/10`) into BGP
from **both** nodes — the active one at a good preference, the standby at a
worse one. Your datacentre router holds both paths and uses the better. When the
active node stops, its path is withdrawn and the router falls back to the path
it already has.

Tailscale does this natively for BIRD, two-state only: advertise or withdraw.
There is no FRR equivalent, which is why you install it yourself.

## Why three states and not two

Two-state is what the BIRD integration does and what [HOWTO.md](HOWTO.md)
builds. The standby advertises nothing, so between the old primary withdrawing
and the new primary being promoted, **nothing anywhere advertises the range**.

Measured in our lab on 7 and 8 December 2026, same hardware, same test:

| | Two-state | Three-state |
|---|---|---|
| Window with no route at the DC router | **~16 s** | **none observed** |
| Time for the next hop to move | ~16 s | **~2.1 s** |
| What bounds that time | Tailscale's election latency | your poll interval |
| Config needed on the DC router | one filter line | an inbound route-map |

The second row is the one that matters most. With a pre-installed backup path,
the DC router switches the moment the old primary **withdraws** — one poll
interval plus BGP propagation. Tailscale's election still takes ~16 s, but it no
longer sits on the data path: by the time the standby is formally promoted, the
router has been using it for 14 seconds already.

The cost is that your datacentre router is no longer "one line of config". It
needs a real inbound policy. If you cannot change policy on that router, use
[HOWTO.md](HOWTO.md) instead — it works, it is just slower and has a gap.

> **If you run with SNAT enabled (the default), you need neither guide.** Return
> traffic is addressed to the subnet router's own LAN address and follows the
> forward path automatically. This whole problem only exists with
> `--snat-subnet-routes=false`.

## Where everything goes

```
    ┌──────────────────────────┐
    │  Datacentre router       │   Step 5: community -> local-preference
    │  (any BGP speaker that   │   inbound, on BOTH neighbours
    │   can match communities) │
    └────────┬────────┬────────┘
             │  BGP   │  BGP
      ┌──────┴───┐ ┌──┴───────┐
      │ Subnet   │ │ Subnet   │   Steps 2, 3 and 4 on BOTH of these
      │ router 1 │ │ router 2 │
      └──────────┘ └──────────┘
```

| What | Where | Which machines |
|---|---|---|
| `jq` package | from your package manager | both subnet routers |
| `tailscale-frr-primary` | `/usr/local/sbin/tailscale-frr-primary` | both subnet routers |
| `tailscale-frr-primary` config | `/etc/default/tailscale-frr-primary` | both subnet routers |
| `tailscale-frr-primary.service` | `/etc/systemd/system/` | both subnet routers |
| Tag/community route-maps | `/etc/frr/frr.conf` | both subnet routers |
| Community → local-pref policy | your BGP config | **datacentre router** |

Both subnet routers get identical files except for one line of config.

## Before you start

On **each** subnet router, confirm all four:

```bash
# 1. Both nodes advertise the SAME routes. Compare the output on both.
tailscale debug prefs | grep -A6 -i advertiseroutes

# 2. Exactly one node reports primary routes; the other reports null.
tailscale status --json | jq '.Self.PrimaryRoutes'

# 3. FRR is running and your BGP session to the datacentre is up.
vtysh -c "show bgp summary"

# 4. jq is installed.
jq --version
```

If step 2 shows `null` on both nodes, or routes on both, Tailscale is not
treating them as an HA pair. Fix that first — there is nothing to fail over. The
usual cause is that the two nodes advertise slightly different route lists, or
that the standby's routes were never approved in `autoApprovers`. An unapproved
route on the standby means it can never be promoted, and your failover silently
has nowhere to go.

Install `jq` if missing:

```bash
dnf install -y jq      # RHEL / Amazon Linux
apt install -y jq      # Debian / Ubuntu
```

Also confirm your datacentre router can match BGP communities on inbound routes.
Every mainstream BGP implementation can. If yours cannot, the fallback in step 4
(AS-path prepending) still gives you correct behaviour, just with less control.

## Step 1 — Fill in your values

| Value | Example | Yours |
|---|---|---|
| Tailscale range to advertise | `100.64.0.0/10` | |
| Subnet router 1 BGP ASN | `65001` | |
| Subnet router 2 BGP ASN | `65001` (shared) or `65002` | |
| Datacentre router's ASN | `65000` | |
| Datacentre router's peer IP, from SR1 | `10.10.0.1` | |
| Datacentre router's peer IP, from SR2 | `10.10.0.1` | |
| Non-tailnet prefixes you already advertise | `10.20.0.0/16` | |
| All prefixes the DC router learns from the pair | `10.20.0.0/16`, `10.10.0.0/24` | |

The members may share one ASN or use different ones; both work.

> **Build the community from the datacentre router's ASN, not the local one.**
> If the two members have different ASNs and each tags with its own, the DC
> router needs two community-lists to match what is logically one signal. Using
> a single fixed value — `65000:100` and `65000:200` below — keeps one
> community-list matching both members.

The last row matters more than it looks. The inbound route-map in step 5 ends in
a deny, so any prefix you forget to list there stops being learned the moment you
apply it.

## Step 2 — The agent

The agent is `tailscale-frr-primary`, which ships alongside this document. It is
~280 lines of bash rather than the ~40 of the two-state script, because it has
to read back and reconcile three states rather than toggle two. Copy it from the
distribution rather than retyping it:

```bash
install -m 0755 tailscale-frr-primary /usr/local/sbin/tailscale-frr-primary
bash -n /usr/local/sbin/tailscale-frr-primary && echo "syntax OK"
```

> **If you transfer it by copy-paste, verify it afterwards.** We lost an hour to
> a clipboard that prefixed every line with two spaces — which is invisible,
> passes `bash -n`, and breaks the shebang so systemd cannot execute the file.
> `head -1` must show `#!/usr/bin/env bash` starting at column 1.

Config, on **each** node. Only `CORE_PEER` differs between them:

```sh
# /etc/default/tailscale-frr-primary
LOCAL_ROUTES="10.10.0.0/24 10.20.0.0/16"   # must match --advertise-routes exactly
ADVERTISE="100.64.0.0/10"                  # what to originate into site BGP
CORE_PEER="10.10.0.1"                      # this node's DC router neighbour
TS_IF="tailscale0"
VTYSH="vtysh"                              # containerised FRR: "docker exec frr vtysh"
TAG_PRIMARY=100
TAG_PASSIVE=200
INTERVAL=2
REVERSE_HEALTH=0
```

Three of those need care:

**`LOCAL_ROUTES` must match `--advertise-routes` exactly.** The agent compares
Tailscale's `PrimaryRoutes` against this list to decide whether it has been
elected. A mismatch means the node never sees itself as primary and advertises
passive forever.

**`ADVERTISE` may only contain prefixes reachable via the Tailscale
interface.** The agent installs each one as `ip route <prefix> tailscale0`. If
you also originate a LAN prefix into BGP — something reachable via your local
gateway, not the tailnet — leave it out of `ADVERTISE` and let its existing
static stand. Step 3 keeps it flowing.

**`REVERSE_HEALTH=0` to begin with.** The agent can also withdraw this node's
`--advertise-routes` from the tailnet when its BGP session to the DC router
fails, so the control plane elects the other member. That is genuinely useful —
without it the tailnet direction and the site direction can disagree about who
is primary — but it writes to the Tailscale control plane and it fails toward
"session down" when FRR cannot be queried. Commission the route-injection half
first, prove it, then turn this on and test it separately.

The unit:

```ini
# /etc/systemd/system/tailscale-frr-primary.service
[Unit]
Description=Sync FRR BGP advertisements with Tailscale subnet router election
After=tailscaled.service frr.service
Wants=tailscaled.service frr.service

[Service]
Type=simple
EnvironmentFile=-/etc/default/tailscale-frr-primary
ExecStart=/usr/local/sbin/tailscale-frr-primary
Restart=always
RestartSec=2
User=root

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload
```

Do **not** start it yet — step 3 has to be in place first, or it will install
tagged statics that nothing is translating.

## Step 3 — FRR on each subnet router

The agent writes a static route tagged `100` when primary and `200` when
passive. FRR turns the tag into a community on the way into BGP, and the
community decides what is advertised.

Replace `65001` with this node's ASN and `10.10.0.1` with its DC router
neighbour. Everything else is identical on both nodes.

```
! Communities are keyed on the DC router's ASN so one list matches both members.
bgp community-list standard TS-PRIMARY seq 5 permit 65000:100
bgp community-list standard TS-PASSIVE seq 5 permit 65000:200
!
! What the agent is allowed to originate.
ip prefix-list TS-ORIGINATE seq 5 permit 100.64.0.0/10
!
! Non-tailnet prefixes you already originate from a hand-configured static.
ip prefix-list SITE-LAN seq 5 permit 10.20.0.0/16
!
! Stage 1 — tag to community, as statics enter BGP.
route-map TS-ROLE permit 10
 description elected primary subnet router
 match tag 100
 match ip address prefix-list TS-ORIGINATE
 set community 65000:100
 set metric 100
exit
!
route-map TS-ROLE permit 20
 description healthy passive subnet router
 match tag 200
 match ip address prefix-list TS-ORIGINATE
 set community 65000:200
 set metric 200
exit
!
route-map TS-ROLE permit 30
 description untagged statics you manage yourself
 match ip address prefix-list SITE-LAN
exit
!
route-map TS-ROLE deny 99
exit
!
! Stage 2 — community to advertised path. The prepend is a fallback for a
! DC router that ignores communities: it still prefers the primary on AS-path.
route-map TS-OUT permit 10
 match community TS-PRIMARY
exit
!
route-map TS-OUT permit 20
 match community TS-PASSIVE
 set as-path prepend 65001 65001 65001
exit
!
route-map TS-OUT permit 30
 match ip address prefix-list SITE-LAN
exit
!
route-map TS-OUT deny 99
exit
!
router bgp 65001
 address-family ipv4 unicast
  redistribute static route-map TS-ROLE
  neighbor 10.10.0.1 route-map TS-OUT out
  neighbor 10.10.0.1 send-community
 exit-address-family
```

If you are migrating from the two-state design, remove its outbound filter in
the same change — `no neighbor 10.10.0.1 prefix-list ADV-OUT out`. Leaving both
applied is harmless but makes the next fault confusing to diagnose.

> **The `permit 30` clauses are not optional if you originate anything else.**
> Both route-maps end in `deny 99`. Your existing hand-configured statics carry
> no tag and no community, so without a clause that permits them they stop being
> advertised the moment you apply this — and the symptom is a LAN prefix quietly
> disappearing from the DC router while the tailnet prefix works perfectly.

Reload and verify:

```bash
systemctl reload frr
vtysh -c "show route-map TS-ROLE"
vtysh -c "show route-map TS-OUT"
```

**Save the config now.** This is the last safe moment:

```bash
vtysh -c "write memory"
```

After the agent starts, `write memory` would persist its tagged static into
`frr.conf`, and the node would come up after a reboot advertising before
Tailscale has decided whether it is primary.

## Step 4 — The datacentre router

This is the part the two-state design does not need. Both members now advertise
the same prefix; this policy decides which one wins.

```
ip prefix-list FROM-TS seq 5  permit 100.64.0.0/10
ip prefix-list FROM-TS seq 10 permit 10.20.0.0/16
ip prefix-list FROM-TS seq 15 permit 10.10.0.0/24
ip prefix-list FROM-TS seq 20 deny any
!
bgp community-list standard TS-PRIMARY seq 5 permit 65000:100
bgp community-list standard TS-PASSIVE seq 5 permit 65000:200
!
route-map FROM-TS-RTR permit 10
 description elected primary -- wins on local-preference
 match ip address prefix-list FROM-TS
 match community TS-PRIMARY
 set local-preference 200
exit
!
route-map FROM-TS-RTR permit 20
 description healthy passive -- pre-installed backup
 match ip address prefix-list FROM-TS
 match community TS-PASSIVE
 set local-preference 100
exit
!
route-map FROM-TS-RTR permit 30
 description no community -- agent is not driving that router
 match ip address prefix-list FROM-TS
 set local-preference 50
exit
!
route-map FROM-TS-RTR deny 99
exit
!
router bgp 65000
 address-family ipv4 unicast
  neighbor 10.10.0.11 route-map FROM-TS-RTR in
  neighbor 10.10.0.11 soft-reconfiguration inbound
  neighbor 10.10.0.12 route-map FROM-TS-RTR in
  neighbor 10.10.0.12 soft-reconfiguration inbound
 exit-address-family
```

Local-preference is evaluated before AS-path length, so it decides best path on
its own and the prepend never comes into it. Clause 30 catches a path with
neither community — meaning the agent is not running on that member — and ranks
it below both tagged paths rather than discarding it.

Three things to get right here:

**List every prefix you learn from the pair in `FROM-TS`.** `deny 99` drops the
rest. If the subnet routers advertise their own LAN to you, that prefix needs a
line too, or it vanishes when you apply this.

**Do not also set a static local-preference or weight favouring one member.**
It will fight the election: if both nodes ever advertise, a static preference
pins traffic to the wrong one regardless of Tailscale's opinion. Preferences on
your *other* prefixes are fine.

**Do not enable multipath for this prefix.** With SNAT off and exactly one
elected primary, ECMP across the pair sends half the return traffic to the node
that is not primary. In FRR that means no `maximum-paths` in this address
family; check your platform's equivalent.

## Step 5 — Start the agent

Standby first, so a mistake does not disturb the node carrying traffic. On the
node whose `PrimaryRoutes` is `null`:

```bash
systemctl enable --now tailscale-frr-primary
journalctl -u tailscale-frr-primary -n 20 --no-pager
```

Expect one line — `role: unset -> passive` — and then silence. Then the primary:

```bash
systemctl enable --now tailscale-frr-primary
journalctl -u tailscale-frr-primary -n 20 --no-pager
```

Expect `role: unset -> primary`.

> **Repeating `verify: <prefix> has tag none` every two seconds means the agent
> is deleting its own route.** FRR keys a static on prefix and nexthop and
> ignores the tag when deleting, so an implementation that adds the new tag
> before clearing the old one destroys the route it just created. Delete
> unconditionally, then add tagged. The shipped agent already does this; the
> symptom is listed here because it is the obvious way to write it wrong.

## Step 6 — Check it works

On the **primary**:

```bash
vtysh -c "show ip route static json" | jq '."100.64.0.0/10"[0].tag'   # 100
```

On the **standby**: the same prefix, present, with **tag 200**. Under the
two-state design the standby had nothing at all — the standby holding a
differently-tagged route is the whole mechanism.

On the **datacentre router**:

```bash
show bgp ipv4 unicast 100.64.0.0/10
```

**Two paths.** Best via the primary at local-pref 200, backup via the standby at
local-pref 100. One path only means the passive half is not working — check
`send-community` on the standby and that its static carries tag 200.

```bash
ip route show 100.64.0.0/10
```

One next hop, the primary. And confirm nothing else went missing:

```bash
show bgp ipv4 unicast 10.20.0.0/16
show bgp ipv4 unicast 10.10.0.0/24
```

## Step 7 — Test failover

Three terminals.

**Terminal 1 — datacentre router:**

```bash
while true; do echo "$(date +%T.%3N) $(ip route show 100.64.0.0/10)"; sleep 0.2; done
```

**Terminals 2 and 3 — each subnet router:**

```bash
journalctl -u tailscale-frr-primary -f
```

Note `-u`, not the `-t ts-bgp-inject` of the two-state guide — this agent logs
through systemd, not `logger`.

**Stop Tailscale on the active node:**

```bash
date +%T.%3N; tailscale down
```

Expected, and this is the part that differs from two-state:

1. The active node logs `role: primary -> down` and withdraws.
2. **Terminal 1's next hop moves to the other subnet router, with no
   intervening line showing no route**, about one poll interval later.
3. Roughly 15 seconds after that, Tailscale promotes the standby, which logs
   `role: passive -> primary` and re-tags 200→100.
4. Terminal 1 shows **nothing** at step 3 — the next hop was already correct;
   only local-preference changed.

Our lab, with `INTERVAL=2`: `tailscale down` at 15:32:20.281, next hop moved at
15:32:22.425 (**2.1 s**), standby promoted at 15:32:37 (16.7 s). No sample
showed the prefix absent.

Read off from terminal 1: the last line with the old next hop, **any line with
no route at all**, and the first line with the new next hop. The middle one
should not exist. If it does, the passive path was not installed and you have
built the two-state design by accident.

Bring it back:

```bash
tailscale up
```

> The route will **not** move back. Tailscale's election is not pre-emptive:
> once the standby is promoted it stays primary until it goes away. This is
> Tailscale's behaviour, not a fault in this setup.

You may see a brief `primary -> passive -> primary` flap here. The agent has no
debounce on the role, and Tailscale reports a node as `Running` with no primary
routes for a second or two after `tailscale up`. With three states this is a
local-preference wobble rather than a withdrawal, so it is far less harmful than
it would be in the two-state design — but see "Known limitations".

**Then the abrupt case**, which is more representative of a real node failure:

```bash
date +%T.%3N; systemctl stop tailscaled
```

Expect this to behave differently. A stopped daemon produces no clean
withdrawal, so the DC router holds the old path until BGP notices — a hold-timer
expiry, or BFD if you run it. This is the case where the pre-installed backup
helps least, and the number worth measuring in your own environment.

**And the data plane.** Control-plane convergence is not the claim that matters.
With the watcher running, send sustained traffic from a host on your LAN to a
tailnet address and count lost packets across the transition:

```bash
ping -i 0.2 -I <your-lan-host> <a-tailnet-100.x-peer>
```

## Things worth knowing

**Both Tailscale checks are necessary.** `tailscale down` stops the node but it
keeps reporting its last known `PrimaryRoutes` indefinitely. An agent that
counts routes alone never withdraws, both nodes advertise as primary, and
failover appears to do nothing. Gating on `BackendState` as well is what catches
it — and also covers `NeedsLogin`, `NoState`, and the CLI failing outright.

**The agent reads FRR rather than remembering what it did.** If FRR restarts,
the statics vanish; because the agent re-derives both sides every poll, it
simply puts them back. An agent that tracked its own last action would leave the
route withdrawn permanently — the same failure shape as
[tailscale/tailscale#17462](https://github.com/tailscale/tailscale/issues/17462),
where the BIRD integration misses a push notification and stays down until a
daemon restart. Polling is only more robust than pushing if it re-derives state.

**"Cannot read FRR" is not "the route is absent."** On an unreadable `vtysh` the
agent does nothing that poll and says so. Treating it as absent would fire
config commands at an FRR that is merely busy or restarting.

**The tagged statics are deliberately not saved.** No `write memory` while the
service is running, nothing in your config-managed `frr.conf`. They must not
survive a reboot, or a node comes up advertising before Tailscale has elected
it. The agent re-establishes correct state within one poll of starting.

**Your monitoring changes from the two-state design.** Alerting on "exactly one
path" is now wrong — two paths is the healthy state. Alert instead on:

- fewer than two paths for the prefix — a member is not advertising at all
- **no path carrying the primary community** — nobody is elected, or nobody is
  translating the tag; traffic is still flowing over a passive path at this
  point, so this is degraded rather than down, and easy to miss
- **two paths both carrying the primary community** — the election has split

None of those are visible from an individual subnet router.

## Known limitations

**No debounce on the role.** The agent debounces its reverse-health half but not
the election signal, so the transient described in step 7 is not filtered. With
three states it costs a local-preference wobble rather than an outage. If you
add one, note that it now costs proportionally more than it used to: against a
~2 s convergence budget, two or three extra polls are material, where against
the old ~16 s floor they were free.

**The poll interval is now the dominant term.** For two-state it was noise
against Tailscale's election. Here, halving `INTERVAL` roughly halves
convergence. Below about 1 s the `tailscale status --json` call starts to
dominate.

**There is no in-place tag update.** Because FRR does not treat the tag as part
of a static's identity, a primary↔passive transition is a delete and an add
however it is written. The window is sub-millisecond and inside one `vtysh`
transaction, and the other member is advertising throughout, so the DC router
never loses the prefix — but the transition is not literally atomic on the node
making it.

## Advertising specific ranges instead

If you have divided your tailnet into separate ranges per environment using IP
pools, put those in `ADVERTISE` instead of the whole `100.64.0.0/10`, add a
matching `ip prefix-list TS-ORIGINATE` line for each, and keep the list
identical on both members. The DC router can then apply different policy per
range.

The same works for IPv6 — `fd7a:115c:a1e0::/48` with an `ipv6 prefix-list` and
an `address-family ipv6 unicast` block. Tailscale's built-in BIRD integration
can do neither of these: it hardcodes `100.64.0.0/10` and has no IPv6 story.

## If something does not work

| Symptom | Check |
|---|---|
| `verify: <prefix> has tag none` repeating every poll | The agent is adding the tag before clearing the old one, so its cleanup deletes the route it just added. Delete unconditionally, then add tagged. |
| Both nodes advertise as primary | `tailscale status --json \| jq '.Self.PrimaryRoutes'` on both — if both are populated and one is `Stopped`, the `BackendState` gate is missing |
| Neither node has a tagged static | `systemctl status tailscale-frr-primary`; check `LOCAL_ROUTES` matches `--advertise-routes` exactly |
| Agent logs `could not read static routes from FRR` | `VTYSH` is wrong for a containerised FRR, or `vtysh`'s banner is corrupting the JSON — `touch /etc/frr/vtysh.conf` inside the container |
| Only one path at the DC router | `send-community` missing on the standby, or its static is untagged |
| Two paths but identical local-pref | Communities are not arriving — check `send-community` and that the DC router's community-lists use the same values as the subnet routers |
| A LAN prefix disappeared after applying the route-maps | A `permit 30` clause or a `FROM-TS` prefix-list line is missing; `deny 99` is dropping it |
| Tagged static present but nothing at the DC router | `TS-OUT` is filtering it — the community-list values do not match what `TS-ROLE` sets |
| Next hop never moves on failover | The standby's routes are not approved in `autoApprovers`, so it can never be promoted |
| Next hop moves but traffic still fails | A stateful firewall between the two saw the outbound flow via the old node and drops replies via the new one |
| Route moves back and forth repeatedly | Something is setting local-preference or weight statically on the DC router, fighting the election |
