# Building Tailscale HA subnet router failover into an FRR platform

What to implement, and the constraints it has to satisfy. Deliberately
**not** a script — how you run a control loop is a decision about your
platform, and we do not know enough about yours to make it for you.

The reference implementation in [AGENT-GUIDE.md](AGENT-GUIDE.md) is one
way to satisfy this specification. It is ~40 lines of bash because that was the
cheapest way to prove the behaviour, not because bash is the right answer for
a production estate.

## The problem

Tailscale elects exactly one member of an HA subnet router pair as **primary**.
Traffic from the tailnet toward your subnets goes to that node.

With `--snat-subnet-routes=false`, hosts on your network see the original
`100.x` source address and must route replies back toward `100.64.0.0/10`
themselves. If those replies reach the standby, they are dropped. So the
surrounding network has to know which member is currently primary — and find
out again, automatically, every time that changes.

Tailscale solves this for BIRD only: `tailscaled --bird-socket` pushes a route
into BIRD while the node is primary. There is no FRR equivalent and no
`--frr-socket`.

**The gap is not in FRR.** It is a missing control loop between two systems that
both already expose everything needed. What follows is that loop.

## The contract

### Input — from Tailscale, on each subnet router

```
GET  tailscale status --json
     .BackendState            → "Running" | "Stopped" | "NeedsLogin" | "NoState"
     .Self.PrimaryRoutes      → [prefixes] | null
```

```
desired = ADVERTISE   if  BackendState == "Running"
                      AND PrimaryRoutes ∩ (this node's advertised routes) ≠ ∅
        = WITHDRAW    otherwise
```

**Both conditions are required.** This is the single most important line in this
document.

`PrimaryRoutes` is **not** cleared when the node stops. A node shut down with
`tailscale down` continues to report its last known primary routes
indefinitely. We observed exactly this:

```
state=Stopped routes=2
```

An implementation gating on route count alone never withdraws, the control
plane promotes the standby anyway, and you end up with **both members
advertising** — which looks like the mechanism silently doing nothing. Gating
on `BackendState` as well also handles `NeedsLogin`, `NoState`, and the CLI
failing outright, all of which should withdraw.

Equivalent signals, if you would rather not shell out: the same fields are on
the LocalAPI `/localapi/v0/status` endpoint over `tailscaled`'s unix socket.
`tailscale debug watch-ipn-bus` gives push notifications instead of polling —
sub-second, but it is a debug surface with no stability guarantee, and see
"Why polling" below before reaching for it.

### Output — into FRR

Presence or absence of a static route for the tailnet prefix, pointing at the
Tailscale interface:

```
ip route 100.64.0.0/10 tailscale0
```

surfaced to BGP by:

```
router bgp <ASN>
 address-family ipv4 unicast
  redistribute static
  neighbor <PEER> prefix-list ADV-OUT out
```

```
ip prefix-list ADV-OUT seq 10 permit <your existing prefixes>
ip prefix-list ADV-OUT seq 20 permit 100.64.0.0/10
```

How you apply that is yours to choose — `vtysh`, mgmtd's northbound API, ZAPI,
or whatever your config management already drives. The loop only needs to
add it, remove it, and read back whether it is there.

> Omitting `seq 20` is the most common way this fails. The static is installed
> and redistributed, then silently filtered outbound. Everything looks correct
> on the subnet router and nothing arrives upstream.

## Invariants

These are not style preferences. Each one corresponds to a failure we hit.

**1. Derive actual state every cycle. Never cache what you pushed.**

The obvious implementation remembers its last action and acts on changes. If
FRR restarts underneath it, the static vanishes, the cached value still says
"advertising", and **the route never comes back** until something restarts the
loop.

That is the same failure shape as
[tailscale/tailscale#17462](https://github.com/tailscale/tailscale/issues/17462),
where the BIRD integration misses a push notification and leaves the protocol
down until a daemon is restarted — black-holing the route. Read FRR's real
state each cycle and compare against desired. A poller is only more robust than
a pusher if it re-derives rather than remembers.

**2. Reads are three-valued: present, absent, unknown.**

"Could not read FRR" is not "the route is absent". Conflating them means an
unresponsive or restarting FRR gets hammered with writes. On unknown, hold
position and log.

**3. Writes are idempotent, and failures are retried by the next cycle.**

Given invariant 1 you get this for free — but log write failures, or a
persistently broken FRR looks identical to a healthy one.

**4. Never persist the injected static.**

No `write memory`, nothing in your config-managed `frr.conf`. It must not
survive a reboot, or a node comes up advertising before Tailscale has elected
it. The loop re-establishes the correct state within one cycle of starting.

**5. Debounce before acting.**

Tailscale's signal is briefly inconsistent during transitions. We measured a
node reporting itself primary and then correcting two seconds later:

```
16:45:08  primary=up    state=Running routes=2
16:45:10  primary=down  state=Running routes=0
```

A node can transiently advertise before being demoted. Require 2–3 consecutive
consistent readings before changing FRR. Cost is bounded — see the timing
section; you are debouncing against a ~16s floor.

**6. Log transitions, not cycles.**

Steady state must be silent or the journal is useless during an incident. Log
every role change, every disagreement between desired and actual, and every
read or write failure.

## Failure semantics

| Condition | Action |
|---|---|
| `BackendState != Running` | withdraw |
| `tailscaled` unreachable / CLI fails | withdraw |
| `PrimaryRoutes` empty or non-overlapping | withdraw |
| FRR unreachable or unparseable | **hold** — do not guess |
| FRR state disagrees with desired | reapply |
| Partially applied (some prefixes, not others) | reapply |

The asymmetry is deliberate. Uncertainty about **Tailscale** means this node
should not be advertising, so withdraw. Uncertainty about **FRR** means you
do not know what you would be changing, so do nothing.

## What you still have to decide

The things that depend on your environment, which we cannot answer:

**Where the loop runs.** On-box daemon (systemd unit, container sidecar), or an
external controller driving both nodes. On-box is simpler and has no
split-brain between controller and node; external is easier to monitor and
upgrade centrally. Either satisfies this spec.

**What it is written in.** Anything that can read JSON and run a config command.
If you already have a Go or Python agent on these boxes, add it there rather
than introducing a new daemon.

**Which prefixes.** `100.64.0.0/10` is the whole CGNAT range and is what the
BIRD integration hardcodes. If you have partitioned your tailnet with IP pools,
you can inject the specific `/16`s per zone instead and let the upstream router
apply per-zone policy — the native integration cannot do that. Same for IPv6:
`fd7a:115c:a1e0::/48` with a matching `ipv6 prefix-list` and
`address-family ipv6 unicast` block, which BIRD has no story for at all.

**VRF placement.** If the upstream BGP session lives in a VRF, both the static
and the BGP instance change:

```
ip route 100.64.0.0/10 tailscale0 vrf <NAME>
router bgp <ASN> vrf <NAME>
```

and `tailscale0` must be reachable from that VRF — enslaved, or with route
leaking. `tailscaled` does not know about VRFs and will keep managing its
policy routing table 52 in the default VRF regardless. This needs designing
rather than assuming.

**Privileges.** The loop needs read access to `tailscaled` (root, or a user set
via `tailscale set --operator=`) and write access to FRR config (the `frrvty`
group for `vtysh`). If those are different trust domains in your platform, that
shapes where it runs.

## Timing — what to plan around

Measured on a clean `tailscale down` with a 2-second poll:

```
16:49:04  old primary  withdraws
16:49:20  new primary  injects
          ~16 seconds
```

**Essentially all of that is Tailscale's control-plane election latency.** The
poll interval contributes at most one interval at each end, and BGP propagation
is negligible — the sessions stay Established throughout and only a route
update crosses them, so the hold timer never enters into it.

That ~16s applies to a **two-state** implementation, where the standby
advertises nothing and the prefix is absent until the standby is promoted.

**If you implement the three-state design, the election latency leaves the data
path.** Measured on the same lab, 8 December 2026, with the passive member
advertising at a worse preference:

```
15:32:20.281  tailscale down on the primary
15:32:22.425  upstream router's FIB moves to the other member   ~2.1s
15:32:37      control plane promotes the standby                ~16.7s
```

No sample showed the prefix absent, and the promotion 14.6s later changed
nothing upstream — the path was already selected. Convergence is bounded by the
**withdrawal** (one poll interval plus BGP propagation), not by the election.

Three consequences:

- **The poll interval is now the dominant term, not a rounding error.** Against
  a ~16s election floor, tuning below 2s bought nothing; against a ~2s
  withdrawal, halving the interval roughly halves convergence. If you go
  three-state, `INTERVAL` is worth tuning and worth measuring.
- **Debounce costs more than it used to.** Requiring 2–3 consistent reads adds
  one or two intervals to a ~2s budget rather than to a ~16s one. Still
  correct — defect 2 is real — but size it deliberately rather than assuming it
  is free.
- A push-based integration would still save at most one poll interval. That
  remains the quantitative case for not asking for `--frr-socket`, though the
  margin is narrower than the two-state numbers suggested.

Not yet measured, and worth measuring in your environment: the upstream
router's actual **blackhole duration** (the window with no route at all, between
withdrawal and re-injection), and the abrupt-failure case
(`systemctl stop tailscaled`, which forces Tailscale's own offline detection and
will be slower than a clean shutdown). Procedure in
[AGENT-GUIDE.md](AGENT-GUIDE.md) �10.

## Why polling, given BIRD gets push

Not a compromise. Three reasons, in order of weight:

1. **It cannot get stuck.** #17462 is a push consumer stranded on a missed
   edge. A reconciling poller is wrong for at most one cycle, by construction.
2. **The signal is not always clean.** We saw `PrimaryRoutes` persist stale on
   a stopped node and flap during promotion. A poller rides over both; a
   push consumer acts on each edge it receives and nothing else.
3. **It costs ~2s against a ~16s floor.**

The honest framing for an architecture review is not "FRR lacks the hook so we
polled." It is that polling is the more robust consumer of a signal that
demonstrably does not always settle cleanly.

## Platform integration checklist

- [ ] Loop implements the contract above, with all six invariants
- [ ] Both `BackendState` and `PrimaryRoutes` gate the decision
- [ ] Injected static is **not** persisted to `frr.conf`
- [ ] `ADV-OUT`-equivalent outbound filter permits the injected prefix
- [ ] No static local-preference or weight on the injected prefix upstream —
      Tailscale's election decides which path exists; a static preference
      either does nothing or actively fights it
- [ ] `autoApprovers` covers the advertised CIDRs for **both** members — an
      unapproved route on the standby means it can never be promoted, and your
      failover silently has nowhere to go
- [ ] Both members advertise **identical** route sets — partial failover is
      worse than none, because it looks like it worked
- [ ] Monitoring alerts on **neither** member advertising *and* on **both**
      advertising. Neither state is visible from an individual node.
- [ ] Failover drill run and timed, including the abrupt-failure case
- [ ] Documented that failover is **not pre-emptive** — Tailscale does not fail
      back when the original primary returns; the route stays put until the
      current primary goes away

## Scope note

The mechanism has been validated end to end — real upstream router, real HA
pair, real election — but in a lab, on GRE rather than IPsec, measured on the
control plane only. See [history/LAB-VALIDATION.md](history/LAB-VALIDATION.md) for exactly what
was and was not exercised, including the parts still unproven.
