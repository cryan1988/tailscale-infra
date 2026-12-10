# Subnet router BGP advertisement with FRR

The FRR equivalent of [Subnet router BGP advertisement](https://tailscale.com/docs/features/subnet-routers/how-to/bgp),
extended to cover site-to-site with SNAT disabled and an active/passive HA pair.

## Contents of this directory

| Document | What it is |
| --- | --- |
| [HOWTO.md](HOWTO.md) | **The one to send.** Plain install guide — what to install, on which machine, in what order, plus a failover test. Assumes nothing beyond a working FRR and Tailscale HA pair. |
| [PLATFORM-INTEGRATION.md](PLATFORM-INTEGRATION.md) | The contract — inputs, outputs, invariants, failure semantics — with no assumptions about how they run FRR. For someone building this into a platform rather than installing it on a box. |
| **README.md** (this file) | The design. Full active/passive treatment with community/MED/AS-path signalling, reverse health check, and the SNAT-off requirements the upstream doc does not cover. |
| [CLIENT-RUNBOOK.md](CLIENT-RUNBOOK.md) | One concrete implementation of that contract, plus the validation procedure. Assumes working IPsec + BGP and a `vtysh`-driven FRR. |
| [LAB-VALIDATION.md](LAB-VALIDATION.md) | What was actually built and measured in the AWS lab on 7 Dec 2026, including two defects found and an honest list of what is still unproven. |
| [VODAFONE.md](VODAFONE.md) | Mapping onto the live opportunity: requirement analysis, policy-file findings, relationship to tailscale/tailscale#17462, and the open questions. |

The design here and the runbook differ deliberately on one point — whether the
passive member advertises at a worse preference or withdraws entirely. See
"Reconciling the two designs" in [LAB-VALIDATION.md](LAB-VALIDATION.md).

## What the upstream doc does, and why this is more than a translation

`tailscaled --bird-socket=/var/run/bird.ctl` connects to BIRD's control socket and
enables a static protocol named `tailscale` while this node is a primary subnet
router, disabling it otherwise. The whole integration is 100 lines
(`tailscale.com/feature/bird`), and the decision is one predicate:

```go
// feature/bird/bird.go:69
b.isSubnetRouter = hasOverlap(self.PrimaryRoutes(), self.Hostinfo().RoutableIPs())
```

`PrimaryRoutes` is populated by the control plane on exactly one node of an HA
pair, so "am I the primary" is already computed for you and just needs reading.
The BIRD side is a single stanza (`docs/bird/tailscale_bird.conf`):

```
protocol static tailscale {
  ipv4;
  route 100.64.0.0/10 via "tailscale0";
}
```

**FRR has no equivalent hook — there is no `--frr-socket`.** So the integration
moves out of `tailscaled` into a small agent that polls the same signal and
drives `vtysh`. Everything in this directory exists because of that, plus three
requirements the upstream doc does not address:

| Requirement | Upstream doc | Here |
| --- | --- | --- |
| Which router is primary | enable/disable a BIRD protocol | community + MED + AS-path, so the attribute set *is* the answer |
| SNAT disabled | not mentioned | loose RPF, table 52 handling, stateful filtering off, ACLs on original source IPs |
| Failover | links to the HA doc | four failure classes, drills, expected convergence |
| Split-brain (healthy on the tailnet, broken on the site) | not handled | reverse health check withdraws `--advertise-routes` |

## Topology

```
       Site A (10.10.0.0/16)                        Site B (10.20.0.0/16)
                                                    
    ┌──────────────┐                                ┌──────────────┐
    │ site-a-core  │ 10.10.0.1                      │ site-b-core  │ 10.20.0.1
    │   AS 64500   │                                │   AS 64501   │
    └──┬────────┬──┘                                └──────┬───────┘
  eBGP │        │ eBGP                                     │ eBGP
       │        │                                          │
 ┌─────┴────┐ ┌─┴────────┐                          ┌──────┴─────┐
 │ts-rtr-a1 │ │ts-rtr-a2 │                          │ ts-rtr-b1  │
 │.11 ACTIVE│ │.12 PASSIV│                          │            │
 │ AS 64512 │ │ AS 64512 │                          │  AS 64513  │
 └─────┬────┘ └─┬────────┘                          └──────┬─────┘
       │        │                                          │
       └────────┴──────────── tailnet ────────────────────┘
                           100.64.0.0/10
```

Both Site A routers advertise `10.10.0.0/16` to the tailnet; control elects one
primary. Both advertise `100.64.0.0/10` and `10.20.0.0/16` into Site A's BGP.
The agent's job is to make the second election agree with the first, always.

### Why both routers share one AS

AS 64512 on both members gives you loop prevention for free. `ts-rtr-a1`
originates `10.20.0.0/16`; if the core reflects it back toward `ts-rtr-a2`,
`a2` drops it on AS-path loop detection rather than installing a path to Site B
that points back into its own site. Separate ASNs per member require explicit
filtering to get the same property.

## Installable files

| File | Install as |
| --- | --- |
| `frr.conf.ts-rtr-a1` | `/etc/frr/frr.conf` on each subnet router (see per-node deltas in the header) |
| `frr.conf.site-core` | merge into the site core's `/etc/frr/frr.conf` |
| `tailscale-frr-primary` | `/usr/local/sbin/tailscale-frr-primary` (mode 0755) |
| `tailscale-frr-primary.service` | `/etc/systemd/system/` |
| `tailscale-frr-primary.env` | `/etc/default/tailscale-frr-primary` |
| `99-tailscale-subnet-router.conf` | `/etc/sysctl.d/` |

## Step 1 — host prep

```sh
sudo cp 99-tailscale-subnet-router.conf /etc/sysctl.d/
sudo sysctl --system
```

`rp_filter=2` is not optional here. With `--snat-subnet-routes=false`, a packet
from Site B arrives on `tailscale0` carrying its original `10.20.x.x` source.
The return route for `10.20.0.0/16` lives in policy routing **table 52**, not
`main` (`wgengine/router/osrouter/router_linux.go:1574`), and strict reverse
path filtering does not resolve it the way forwarding does. Strict mode drops
the traffic; loose mode accepts it because the source is reachable via some
interface. This is the single most common cause of "the tunnel is up, the
routes are right, and nothing passes".

## Step 2 — Tailscale, on each subnet router

```sh
sudo tailscale up \
  --advertise-routes=10.10.0.0/16 \
  --accept-routes \
  --snat-subnet-routes=false \
  --stateful-filtering=false \
  --advertise-tags=tag:site-a-router \
  --hostname=ts-rtr-a1
```

- `--snat-subnet-routes=false` is what makes BGP necessary at all. With SNAT on,
  every packet entering the site is sourced from the subnet router's own IP and
  return traffic finds its way back by definition. With it off, the site has to
  be told where to send replies — that is the job of the routes below.
- `--accept-routes` installs the remote site's prefixes so this node can forward
  into the tunnel. See the table 52 note in step 3.
- `--stateful-filtering=false` is the current CLI default
  (`cmd/tailscale/cli/set.go:118`), but set it explicitly: site-to-site needs
  non-tailnet → non-tailnet forwarding, which stateful filtering blocks.
- Tag both members identically so one `autoApprovers` entry covers the pair.

Tailnet policy:

```jsonc
{
  "tagOwners": {
    "tag:site-a-router": ["autogroup:admin"],
    "tag:site-b-router": ["autogroup:admin"],
  },
  "autoApprovers": {
    "routes": {
      // Both HA members auto-approve, so a failover never waits on a human.
      "10.10.0.0/16": ["tag:site-a-router"],
      "10.20.0.0/16": ["tag:site-b-router"],
    },
  },
  "acls": [
    // With SNAT off, the receiving router matches the ORIGINAL source IP, not
    // the subnet router's tailnet IP. Both directions need an explicit rule.
    {"action": "accept", "src": ["10.10.0.0/16"], "dst": ["10.20.0.0/16:*"]},
    {"action": "accept", "src": ["10.20.0.0/16"], "dst": ["10.10.0.0/16:*"]},
  ],
}
```

Forgetting the CIDR-source ACLs is the second most common failure, and it looks
exactly like a routing problem: the path is correct end to end and packets are
dropped at the far router.

## Step 3 — FRR

```sh
sudo apt install frr
sudo sed -i 's/^bgpd=no/bgpd=yes/;s/^bfdd=no/bfdd=yes/' /etc/frr/daemons
sudo cp frr.conf.ts-rtr-a1 /etc/frr/frr.conf    # edit hostname/router-id per node
sudo systemctl enable --now frr
```

### Table 52, and why `redistribute kernel` will not work

Tailscale installs all of its routes — including the remote site's prefixes
learned via `--accept-routes` — into policy routing table 52, reached by an
`ip rule` at pref 5270 (`baseIPRules`, `router_linux.go`). Zebra only watches
`main`. So:

- `redistribute kernel` and `redistribute connected` see **nothing** from
  Tailscale. Not a bug, not a tuning problem; the routes are in another table.
- The fix is the explicit static routes the agent installs, which live in `main`
  and are therefore redistributable.
- Both copies coexist harmlessly: table 52 is consulted before `main` for
  non-marked packets, and both point at `tailscale0`. The `main` copy exists to
  be advertised, not to forward.

### How primary-ness is carried in the path

The agent sets a route tag; FRR translates tag → role → path attributes:

| State | Static route | Community | MED | AS-path |
| --- | --- | --- | --- | --- |
| Primary | `tag 100` | `64512:100` | 100 | normal |
| Passive | `tag 200` | `64512:200` | 200 | prepended ×3 |
| Down | absent | — | — | withdrawn |

The core maps the community to local-preference (200 primary / 100 passive).
Local-pref is evaluated before AS-path length, so it decides best path on its
own; the prepend and MED are belt-and-braces for a core that ignores the
community — including third-party kit you do not control.

Two design choices worth understanding:

**The passive advertises instead of withdrawing.** BIRD's integration is binary:
primary advertises, passive does not. That leaves a gap during failover — the
old primary withdraws before the new one is elected, and for that window the
core has no path at all. Advertising the passive at a worse preference keeps a
pre-installed backup in the core's table, so failover is a best-path
recomputation, not a route installation. The passive can genuinely forward
site → tailnet traffic: primary election only governs the tailnet → site
direction, so any member can carry return traffic. It is merely asymmetric,
which is why we de-prefer rather than permit it.

**Role transitions add before they remove.** On a primary ↔ passive change the
agent issues `ip route <prefix> tailscale0 tag <new>` followed by
`no ip route <prefix> tailscale0 tag <old>`, both inside one `vtysh`
transaction. If FRR updates the tag in place the second command is a harmless
"Can't find static route"; if it instead keeps a second entry, the second
command removes it. The ordering means the prefix is never absent mid-switch
under either behaviour. The agent then reads back `show ip route static json`
and logs a mismatch rather than reporting a role it is not actually
advertising; a failed verify leaves the cached role unset so the next poll
retries.

**Do not enable ECMP across the pair.** `no bgp bestpath as-path multipath-relax`
is in the core config deliberately: with SNAT off and exactly one elected
primary, load-sharing across both members sends half the return traffic to the
node that is not primary.

**Graceful restart is disabled** on these sessions. GR preserves routes through
precisely the failures you want to fail over on.

## Step 4 — the agent

```sh
sudo install -m 0755 tailscale-frr-primary /usr/local/sbin/
sudo cp tailscale-frr-primary.env /etc/default/tailscale-frr-primary
sudo cp tailscale-frr-primary.service /etc/systemd/system/
sudo systemctl enable --now tailscale-frr-primary
```

Requires `jq`. `LOCAL_ROUTES` must match `--advertise-routes` **exactly** —
`PrimaryRoutes` is compared against it as a literal prefix string, mirroring
`hasOverlap`. `10.10.0.0/16` does not match an advertised `10.10.0.0/16` written
elsewhere as two /17s.

### It reconciles, it does not edge-trigger

Every 2s the agent reads **both** sides — the desired role from
`tailscale status --json`, and the role FRR is actually advertising from
`show ip route static json` — and acts only on a difference. It never compares
against a variable holding what it last pushed.

That distinction is the whole reason to prefer polling over the BIRD-style push
model, and it is easy to lose. An agent that remembers its last action gets
permanently stuck if FRR restarts underneath it: the static vanishes, the cached
role still says "primary", and nothing re-adds it. That is the same failure
shape as [#17462](https://github.com/tailscale/tailscale/issues/17462), where a
missed push notification leaves BIRD's protocol down until a daemon is
restarted. Polling is only more robust than pushing if it re-derives state
rather than caching it.

Consequences worth knowing:

- An FRR restart, a hand-edit during debugging, or a half-applied `vtysh`
  transaction all self-heal within one poll.
- If `vtysh` cannot be read the agent logs and does **nothing** that poll.
  Treating an unreadable FRR as "empty" would spam add commands at a daemon
  that is merely busy or restarting.
- There is no startup withdraw. `newBird()` disables its protocol on start
  because it cannot read BIRD's current state; this agent can, so the first
  reconcile settles it. An unconditional withdraw would mean every agent
  restart briefly pulled the prefix out of BGP on a healthy primary.

### The reverse health check

The agent also watches its own BGP session to the core, and if that session is
down for 3 consecutive polls it runs `tailscale set --advertise-routes=` to
withdraw from the tailnet, restoring after 5 good polls.

This closes a split-brain that the BIRD integration cannot see. If FRR dies but
`tailscaled` is healthy, control still considers this node primary and keeps
sending Site A traffic to it, while the core — having lost the session — sends
return traffic to the other member. With SNAT off and stateful firewalls
anywhere in the path, that asymmetry breaks connections. Withdrawing from the
tailnet forces control to elect the member that can actually carry traffic.

Route approval is sticky per node and prefix, so re-advertising after recovery
does not wait for an admin. Set `REVERSE_HEALTH=0` to disable this half if your
config management also manages `--advertise-routes` and would fight the agent.

## Verification

On the active router:

```sh
tailscale status --json | jq '.Self.PrimaryRoutes'   # ["10.10.0.0/16"]
systemctl status tailscale-frr-primary
vtysh -c 'show ip route static'                      # tag 100 on both prefixes
vtysh -c 'show bgp ipv4 unicast 100.64.0.0/10'       # Community: 64512:100
vtysh -c 'show bfd peers brief'
```

On the passive: same, but `PrimaryRoutes` is absent and the tag is 200.

On the core — the real test, both paths present and the primary winning:

```sh
vtysh -c 'show bgp ipv4 unicast 100.64.0.0/10'
```

```
  64512                              <- best, from .11, community 64512:100
    10.10.0.11 from 10.10.0.11
      Community: 64512:100
      Localpref: 200
      Best #1
  64512 64512 64512 64512            <- backup, from .12, prepended
    10.10.0.12 from 10.10.0.12
      Community: 64512:200
      Localpref: 100
```

Then end to end, from a non-Tailscale host in Site A — which is the only test
that proves SNAT is really off:

```sh
ping 10.20.5.10
# on ts-rtr-b1, confirm the ORIGINAL source arrives, not a 100.x address:
sudo tcpdump -ni tailscale0 icmp
```

## Failover drills

Run all four. They fail in different places and the third is the one most
setups get wrong.

| # | Drill | Detection | Expected |
| --- | --- | --- | --- |
| 1 | `tailscale down` on active | agent poll, ≤2s + control election | Old active → tag 200; new active → tag 100. Core reconverges on local-pref. No withdraw at any point. |
| 2 | `systemctl stop frr` on active | reverse health, 3 polls (~6s) | Active withdraws `--advertise-routes`; control elects the peer; both directions move together. |
| 3 | `ip link set <lan-if> down` on active | BFD ~900ms, then reverse health | Core fails over on BFD immediately; agent withdraws from the tailnet a few seconds later so the tailnet direction follows. |
| 4 | Hard power off active | BFD ~900ms + control (~15s) | Core fails over on BFD. Control marks the node gone after `GoneTooLong` (15s, `corp/control/cfgdb/tailnetcache.go`) and elects the peer, which upgrades to tag 100. |

Drill 3 is the instructive one: BGP converges in under a second while the
tailnet direction takes several seconds, so there is a window of asymmetric
routing. If your path has stateful firewalls, that window drops established
flows. Shorten it with `PEER_DOWN_POLLS=1` and `INTERVAL=1` if that matters
more to you than flap resistance.

For each drill, confirm **both** directions moved — `.Self.PrimaryRoutes` on the
pair and the core's best path — not just that traffic resumed. Traffic resuming
over an asymmetric path is the failure mode this design exists to prevent, and
it looks like success from a ping test.

## Verification status

Be aware of what has and has not been exercised, because it affects how you
should stage this.

**The core mechanism is confirmed.** An AWS lab on 7 Dec 2026 built a real
upstream router and a real HA pair, and proved that the injected
`100.64.0.0/10` follows Tailscale's election with no manual intervention:
~16 seconds from `tailscale down` to the upstream router re-homing, essentially
all of it control-plane election latency rather than anything in FRR. The BGP
sessions stayed Established throughout. Full record, including the exact
build and the measured log lines, in [LAB-VALIDATION.md](LAB-VALIDATION.md).

That lab independently rediscovered one trap this agent already handles —
`.Self.PrimaryRoutes` stays populated after `tailscale down`, so a probe gating
on route count alone never withdraws. `ts_role()` gates on `BackendState` first,
so it was never exposed. It also surfaced one gap this agent still has: a node
can transiently report `Running` with `routes=0` in the seconds after
`tailscale up`, which argues for a short debounce before acting.

**This agent specifically** is tested against stubbed `tailscale` and `vtysh`:
role detection for all four inputs (primary, passive, `BackendState != Running`,
daemon unreachable), the mismatched-`LOCAL_ROUTES` case, the exact `vtysh`
command sequences for every transition, read-back verification including the
mismatch path, BGP session state parsing, and the withdraw/restore calls.

The reconcile loop is tested against a stateful `vtysh` stub (8 Dec 2026):
promotion, demotion, re-promotion, **recovery from a wiped FRR state within one
poll**, withdrawal on `BackendState=Stopped` with stale `PrimaryRoutes`,
withdrawal when the `tailscale` CLI fails outright, and no-action-taken with the
cached state left untouched when `vtysh` returns unparseable output.

The stub reproduces the containerised-FRR banner **on stdout**, which is what
caught the three bugs described below.

### Reading JSON out of a containerised FRR

Every `vtysh` invocation against a container missing `/etc/frr/vtysh.conf`
prints a banner before the payload:

```
% Can't open configuration file /etc/frr/vtysh.conf due to 'No such file or directory'.
Configuration file[/etc/frr/frr.conf] processing failure: 11
```

Whether that lands on stdout or stderr varies by build, so `2>/dev/null` is not
sufficient. Every JSON read goes through `vtysh_json()`, which strips anything
before the first brace and then validates with `jq -e .`, returning non-zero
rather than empty on failure. The distinction matters at all three call sites:

| Call site | If a parse failure were read as "empty" |
| --- | --- |
| `frr_role` | the agent never advertises, silently — it looks healthy and does nothing |
| `verify_frr` | every apply reports a false mismatch |
| `core_session_established` | **the reverse health check de-advertises a healthy node from the tailnet** |

Fix it at source where you can — `docker exec frr touch /etc/frr/vtysh.conf` —
but do not depend on someone having done so.

Related: `log()` writes to **stderr**, deliberately. `frr_role()` and
`ts_role()` are called via command substitution, so anything they print on
stdout becomes their return value; a log line on stdout turns into a bogus role
string that then compares unequal to everything and drives a reapply every
poll. systemd captures both streams, so nothing is lost from the journal.

**Still not exercised against real FRR.** The lab ran the simpler PoC injector,
not this agent. The `frr.conf` files in this directory have not been parsed by
FRR, and the in-place-tag-update behaviour is handled defensively rather than
confirmed. The three-state (primary/passive/withdrawn) design and the reverse
health check are both untested on real hardware. Before production, on a lab
pair:

1. `vtysh -C -f /etc/frr/frr.conf` to syntax check both configs.
2. Flip roles by hand and watch the core: `vtysh -c 'configure terminal' -c 'ip route 100.64.0.0/10 tailscale0 tag 200'`,
   then confirm on the core that the prefix changed attributes without ever
   disappearing (`show bgp ipv4 unicast 100.64.0.0/10` plus
   `bgp log-neighbor-changes` / `debug bgp updates`).
3. Run all four failover drills.

Also still unmeasured, in the lab and here: the upstream router's actual
blackhole duration during the transition, the abrupt-failure
(`systemctl stop tailscaled`) number, and any data-plane impact.

## Notes and limits

- **Failover is not pre-emptive.** Tailscale's election does not fail back when
  the original primary returns; the current primary keeps the role until it goes
  away. Observed directly in the lab. Expect it rather than treating it as a
  fault, and say so in any client writeup — it affects how drills read.
- Polling, not events. `tailscale debug watch-ipn-bus` would give push updates
  and sub-second role changes; 2s polling is chosen for operability. The
  convergence floor on tailnet-side failures is control's `GoneTooLong` (15s)
  anyway, so a faster local poll mostly shortens drill 1 and 2.
- IPv4 only as written. For IPv6 add a matching `ipv6 prefix-list`, an
  `address-family ipv6 unicast` block, and `fd7a:115c:a1e0::/48` plus the remote
  ULA to `ADVERTISE`.
- Active/active is a different design. Two simultaneous primaries for the same
  prefix are not something control will elect; if you want both members
  forwarding, split the site into disjoint prefixes and run two independent
  pairs.
- The agent writes `/etc/frr/frr.conf` state via `vtysh` without `write memory`,
  so its statics are deliberately not persisted — a cold boot starts withdrawn
  and the agent re-establishes the correct role. Do not `write memory` while
  debugging, or you will persist a stale role.
