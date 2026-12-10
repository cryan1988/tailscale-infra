# Tailscale HA subnet router failover for FRR

Make BGP follow Tailscale's subnet router election, so both directions of
traffic always use the same node.

Tailscale supports HA subnet routers: two nodes advertise the same on-prem
prefix and the control plane elects one of them as primary. That decides
**tailnet → DC**. The opposite direction, **DC → tailnet**, is decided by your
BGP, which has no idea what Tailscale elected. Nothing connects the two.

When they disagree, traffic leaves by one node and returns by the other. With
`--snat-subnet-routes=false` — no source NAT, so the DC sees real tailnet
addresses — that asymmetry is visible to every stateful device in the path.

Tailscale ships an answer for BIRD only
([`--bird-socket`](https://tailscale.com/kb/1103/exit-nodes)). FRR has no
equivalent control socket. **`tailscale-frr-primary` is that missing piece for
FRR**: a ~290-line bash daemon that polls `.Self.PrimaryRoutes` and drives
`vtysh` to match.

## Start here

**[AGENT-GUIDE.md](AGENT-GUIDE.md)** — what the agent does, how to install and
configure it, the BGP policy it expects, how to adapt it to your environment,
and five tests to prove it works.

**[TOPOLOGY.md](TOPOLOGY.md)** — the lab this was built and validated in, as a
diagram plus a full table of every address, ASN and setting. Every example in
this repository uses those values.

## How it works, in short

The agent runs on each subnet router. Every 2 seconds it reads the desired role
from Tailscale and the actual role from FRR, and reconciles any difference by
rewriting a single tagged static route:

| Role | FRR static tag | Community | Local-pref at the core |
|---|---|---|---|
| primary | 100 | `65000:100` | 200 — best path |
| passive | 200 | `65000:200` | 100 — installed backup |
| down | no route | — | withdrawn |

Two properties are worth calling out:

- **Three states, not two.** The standby node keeps advertising at a worse
  preference, so its path is already in the core's table. Failover is a
  best-path recomputation, not a route installation, and the prefix is never
  absent. Sampling the core's FIB at 20 Hz through a failover showed a single
  clean transition with no empty sample.
- **It reconciles, it does not trigger.** Every poll re-derives state from both
  sides rather than remembering what it last pushed. An agent that caches gets
  permanently stuck when FRR restarts underneath it — the same failure shape as
  [tailscale/tailscale#17462](https://github.com/tailscale/tailscale/issues/17462).

## Files

| File | Goes where |
|---|---|
| `tailscale-frr-primary` | `/usr/local/sbin/` on each subnet router |
| `tailscale-frr-primary.env` | `/etc/default/tailscale-frr-primary` on each subnet router |
| `tailscale-frr-primary.service` | `/etc/systemd/system/` on each subnet router |
| `99-tailscale-subnet-router.conf` | `/etc/sysctl.d/` on each subnet router |
| `frr.conf.alpha` | `/etc/frr/frr.conf` on the first subnet router |
| `frr.conf.beta` | `/etc/frr/frr.conf` on the second subnet router |
| `frr.conf.core` | merge into the DC core router's `/etc/frr/frr.conf` |

`frr.conf.alpha` and `frr.conf.beta` are the two members of the lab's HA pair.
Diff them against each other to see exactly what has to differ per node — it is
four values: hostname, router-id, local ASN and BGP neighbour.

The names `alpha` and `beta` are deliberately neutral. The primary/standby role
is elected by Tailscale and moves between the nodes, so naming a box after a
role guarantees the name eventually lies. Read the tag, never the hostname.

| Document | What it is |
|---|---|
| [AGENT-GUIDE.md](AGENT-GUIDE.md) | Install, configure, adapt, test. The one to read first. |
| [TOPOLOGY.md](TOPOLOGY.md) | Lab diagram and the full value reference. |
| [PLATFORM-INTEGRATION.md](PLATFORM-INTEGRATION.md) | The contract — inputs, outputs, invariants, failure semantics — for building this into a platform rather than installing it on a box. |

### `history/`

Dated records of how this was built and measured. They are a log of what
happened on specific days, **not instructions to follow** — where they disagree
with `AGENT-GUIDE.md`, the guide is current.

| Record | Date |
|---|---|
| [history/LAB-VALIDATION.md](history/LAB-VALIDATION.md) | 7 Dec 2026 — what was built and measured, three defects found, and what was left unproven |
| [history/CUTOVER.md](history/CUTOVER.md) | 8 Dec 2026 — migration from a predecessor script to this agent, and the defect that surfaced during it |
| [history/TESTS.md](history/TESTS.md) | 9 Dec 2026 — the failover test plan, with observers and failure signatures |

## Status

**Validated in the lab:** the election-follows-BGP mechanism, three-state
advertisement, reconciliation after an FRR restart, graceful and abrupt
failover, and the absence of a blackhole window during a transition.

**Not validated:**

- **Reverse health** (`REVERSE_HEALTH`) ships **disabled**. The code is written
  and reviewed but has never been exercised. Until it is, the "BGP failed over
  but Tailscale did not" case has no automatic mitigation. See AGENT-GUIDE.md
  §6 and Test 5.
- **BFD.** `bfdd` is not enabled, so abrupt link-failure detection is the BGP
  hold timer — 9 s, rather than roughly 900 ms with BFD.
- **Data-plane impact** during failover has been measured on the DC side only.

**Known limitations** are listed in full in AGENT-GUIDE.md §11. The two most
likely to bite: a dead agent leaves a stale advertisement with nothing to
correct it, and putting more than one prefix in `LOCAL_ROUTES` can split the
pair, because Tailscale elects a primary *per prefix*.

**The floor on tailnet-side failover is Tailscale's election**, around 15
seconds. No change to this agent can improve that — it is a control-plane
property and it applies equally to the BIRD integration. The DC-side direction
converges in milliseconds; plan around the asymmetry.

## Requirements

Linux with systemd, bash 4+, `jq`, a Tailscale client, and FRR with `bgpd` and
`staticd`. The agent runs as root. Both nodes must advertise the same prefix and
have it approved.

Kernel settings matter more than they look — `ip_forward=1` and **loose**
reverse-path filtering (`rp_filter=2`, not strict). With no SNAT and an HA pair,
return traffic can legitimately arrive at the node that never saw the outbound
packet, and strict RPF drops it. Ship `99-tailscale-subnet-router.conf` rather
than setting these by hand, or the pair breaks at the next reboot in a way that
looks like a routing fault.
