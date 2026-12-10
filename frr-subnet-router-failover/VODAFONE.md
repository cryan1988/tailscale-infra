# Vodafone — how this maps, and what is still open

Analysis of the Vodafone Service Operations proposal against the FRR work in
this directory. Confirmed on a call: **HA pair of subnet routers, SNAT off**
(they need the original untranslated addresses for compliance), **FRR**.

## The one-line position

Tailscale's own guidance to Vodafone already says:

> "datacenter-side routes need to be updated to point to the active router
> during a failover event"

That is exactly what this automates. It is not a new capability being invented
— it is the automation of a requirement they have already been told they have,
and which today has no FRR implementation.

## Requirement mapping

| Lab | Vodafone |
|---|---|
| B1 / B2 — HA subnet routers advertising `172.20.0.0/16` | Subnet routers advertising `10.10.0.0/16`, `10.210.0.0/16` into the tailnet |
| A — upstream router learning `100.64.0.0/10` over BGP | The datacentre router that needs to reach Azure landing zones |
| `100.64.0.0/10` injected by whichever node is active | Same |
| GRE tunnels between A and B | Direct L3 adjacency in the DC — lab scaffolding only, not architectural |

The structure is right. A stands in for whatever BGP speaker sits upstream in
the DC, and **FRR only has to run on the subnet routers** — the upstream peer
can be Cisco, Juniper, anything. That broadens applicability considerably.

## Why SNAT-off makes this unavoidable in both directions

The Tailscale BGP page frames this as a return-path problem under reverse-path
filtering. Vodafone's design needs it on the **forward** path too.

The Azure landing zones are native Tailscale nodes addressed out of the IP pools
(`100.90.0.0/16`, `100.91.0.0/16`), not subnet-routed ranges. So:

- **DC → Azure.** A host at `10.10.x.x` initiates to `100.90.x.x`. For that
  packet to leave the DC it needs a route for the CGNAT range pointing at a
  subnet router. SNAT has nothing to do with it — this is plain forward-path
  routing.
- **Azure → DC.** With SNAT off the DC host sees the untranslated `100.90.x.x`
  source and must reply toward it, which needs the same route, and it must point
  at the **active** node or RPF drops it.

With SNAT on they would need only the first. They need both.

## Two "advertise" operations — easily confused

The proposal uses the word for both. They go in opposite directions and carry
different prefixes.

| Direction | Protocol | Prefixes | Moves on failover? |
|---|---|---|---|
| Subnet router → tailnet | Tailscale `--advertise-routes` | `10.10.0.0/16`, `10.210.0.0/16` | **No** — both nodes advertise always; Tailscale elects which is used |
| Subnet router → DC router | BGP / FRR (this work) | `100.64.0.0/10`, or the two `/16`s | **Yes** — only the active node announces |

One box, two roles.

## Findings on the policy file

### `autoApprovers` looks wrong

As written:

```jsonc
"autoApprovers": {
  "routes": {
    "100.90.0.0/16": ["tag:azure-zone1"],
    "100.91.0.0/16": ["tag:azure-zone2"]
  }
}
```

`autoApprovers.routes` governs who may advertise a CIDR **as a subnet route**.
Those two prefixes are IP pools — node addresses assigned to tagged devices —
not subnet routes anyone advertises. As written it auto-approves
`tag:azure-zone1` advertising `100.90.0.0/16` as a subnet route, which is not a
thing the pool mechanism does.

What should be there is the DC side:

```jsonc
"autoApprovers": {
  "routes": {
    "10.10.0.0/16":  ["tag:dc-subnet-router"],
    "10.210.0.0/16": ["tag:dc-subnet-router"]
  }
}
```

**This matters specifically for failover.** An unapproved route on the standby
means it can never be elected primary, so the failover has nowhere to go — and
you only find out during a failure.

### The reverse grants are probably unnecessary

The proposal mirrors every grant:

```jsonc
{"src": ["ipset:dc-project1"],  "dst": ["ipset:azure-zone1"], "ip": ["tcp:443"]}
{"src": ["ipset:azure-zone1"],  "dst": ["ipset:dc-project1"], "ip": ["tcp:443"]}
```

Tailscale's packet filter is **stateful**, so the first grant already allows the
replies of those connections back. You never write a reverse grant just to let
responses through. The second block exists only to permit connections
*initiated* from the Azure side.

So the question for Vodafone is: which side actually opens the sessions?

- DC hosts call landing-zone services, nothing initiated the other way → drop
  the second block; it grants unused inbound reachability into the datacentre.
- Landing-zone workloads also call back into DC services on 443 → both needed.
- Mixed per project → split them rather than mirroring everything.

A symmetric copy-paste is often a sign nobody has established which direction
initiates, and for a deny-by-default design the whole value is in not granting
the unused direction.

### Prefer tags over IP sets as `src` on the Azure side

`ipset:azure-zone1` is `100.90.0.0/16`, which only means "azure-zone1" because
the IP pool assigns that range to `tag:azure-zone1`. Using
`"src": ["tag:azure-zone1"]` expresses the intent directly and does not silently
break if pool assignment changes. The IP set is the right construct for the DC
side, where there are no Tailscale identities to reference — those are
subnet-routed CIDRs.

## Relationship to tailscale/tailscale#17462

[#17462](https://github.com/tailscale/tailscale/issues/17462): two subnet
routers, same route, `--snat-subnet-routes=false`, BIRD integration. On failover
the newly-promoted node's `tailscaled` never signals BIRD, the protocol stays
down, and the route is black-holed until someone restarts `tailscaled` or
`bird`. Open since October 2025, labelled April 2026, no maintainer comment.

**That is exactly Vodafone's topology.**

What our lab observed that sits in the same area:

1. **Stale `PrimaryRoutes` on a stopped node** — `BackendState=Stopped` while
   `.Self.PrimaryRoutes` still listed both prefixes. Primary-route state is not
   reconciled when the backend stops.
2. **The signal flaps during transition** — `primary=up state=Running routes=2`
   at 16:45:08, then `primary=down state=Running routes=0` at 16:45:10.

Both are primary-route state transitions not settling consistently. A **polling**
consumer rides over that — it re-reads and self-corrects on the next tick. A
**push** consumer like the BIRD client sees one edge, acts on it, and if the
final state never generates another notification it stays wrong until restarted.
That is a plausible mechanism for the reported symptom and fits "restarting
either daemon fixes it" precisely, since a restart forces a full state read.

**Stop short of calling it the cause.** We never instrumented the BIRD
notification path, and our evidence is about the *departing* node while the bug
is about the *promoted* one.

### The experiment that would settle it

Cheap and decisive. Reproduce the failure with the BIRD integration, then on the
newly-promoted node, while BIRD still shows the protocol down:

```bash
tailscale status --json | jq '{state: .BackendState, primary: .Self.PrimaryRoutes}'
birdc show protocols
```

- `PrimaryRoutes` populated while BIRD is down → `tailscaled` knows it is
  primary and failed to notify. Bug is in the BIRD client / notification path.
- `PrimaryRoutes` empty → the node does not know it is primary. Bug is upstream
  in netmap or primary-route handling, and the BIRD client is behaving correctly
  on bad input.

That single output splits the problem in half, and it is exactly what the issue
is missing — open with no logs and no comments.

### Commercial consequence

The FRR implementation is **immune to this bug by construction**. It polls, so
it cannot get stuck in a stale state; worst case it is wrong for one poll
interval. That is not a side effect, it is a genuine architectural advantage
over the push model, and it means Vodafone can have a working answer now rather
than waiting on an upstream fix.

Which reframes the ask: this is not only "can we add FRR support", it is "the
existing BIRD integration has an unresolved HA failover bug, and a polling-based
approach avoids it."

### Worth contributing back

Three things to put on #17462 that are not there today:

1. The stale-`PrimaryRoutes`-when-`Stopped` observation, with log lines —
   independently reproducible, no BIRD required.
2. The transient up/down flap on `tailscale up`, with timestamps.
3. The discriminating test above, so whoever picks it up knows which half to
   look in.

A decent contribution to an issue that has had no engagement since filing, and
it establishes credibility for the broader integration conversation.

## On `--frr-socket` vs scripting

The socket framing is the wrong shape for FRR.

The BIRD integration works because BIRD has a single control socket with a
simple protocol `tailscaled` can speak directly — the whole feature is ~100
lines. FRR's equivalents are `vtysh`, the mgmtd northbound API, or ZAPI: all
heavier, all more version-sensitive, and all of which would make `tailscaled`
carry FRR-specific surface area indefinitely. You would be signing up to track
FRR releases.

**The better upstream ask is a stable, documented "am I the active subnet
router" signal.** That makes the scripting pattern supportable for FRR,
OpenBGPD, VyOS, or anything else, with no per-daemon code in `tailscaled`. That
signal nearly exists already; what the lab found is that it is unreliable on its
own.

## Answering the scoping question

> "helping them build and support the integration, whether that's a new
> `--frr-socket` or similar flag, or just external custom scripting, would be
> appropriate and reasonable work for a Forward Deployed Engineer such as
> yourself. But I don't want to sign us/you up for something you're not
> comfortable with."

What can now be asserted with evidence rather than a guess:

- The external-scripting route is ~20 lines plus a systemd unit for a PoC,
  roughly a hundred hardened. Stock FRR, no patches.
- It has been **built and measured**: ~16s from `tailscale down` to the upstream
  router re-homing, essentially all of which is Tailscale's election latency
  rather than anything in the integration.
- Two implementation traps were found that anyone else would hit:
  `.Self.PrimaryRoutes` persisting stale when the daemon is stopped, and the
  transient `Running`-but-not-yet-primary window after `tailscale up`.
- It is immune to #17462 by construction.
- It is deployable without waiting on upstream.

Be precise about what is **not** proven — see "Not proven" in
[LAB-VALIDATION.md](LAB-VALIDATION.md): the A-side blackhole duration, the
abrupt-failure number, any data-plane measurement, and production packaging.

On the comfort question: the scripting work is small and it is now done. The
open-ended part is "support". If that means owning a production integration
across FRR versions, scope it as **documented pattern plus reference
implementation**, not a supported product surface. That is a reasonable thing to
commit to.

## What to actually send them

[PLATFORM-INTEGRATION.md](PLATFORM-INTEGRATION.md) — the contract, not a
script. We do not know how Vodafone run FRR (containerised, on metal, under
which config management, in which VRF), and the implementation details that
dominated our lab are artefacts of our setup rather than requirements.

What transfers regardless of their deployment:

- The decision rule, including the `BackendState` AND `PrimaryRoutes` gate.
  That is a Tailscale API property and has nothing to do with FRR.
- Reconcile rather than edge-trigger, and three-valued reads. Architectural,
  language- and platform-independent.
- The ~16s figure and the fact that it is control-plane election latency, not
  integration overhead — which is what they will plan around.
- Non-pre-emptive failover, and the transient inconsistency during promotion.
- The policy-file items in this document.

What does **not** transfer and should not be sent: the containerised-FRR
`vtysh.conf` banner handling, `docker exec` wrapping, GRE-versus-IPsec, the
tunnel endpoint `/32` pin, and the jq parsing. All specific to how we stood the
lab up.

Worth stating plainly in the covering note: **the gap is not in FRR.** It is a
missing control loop between two systems that both already expose everything
needed. That framing makes it a few days of platform work on their side rather
than a Tailscale feature request they have to wait for.

## Open questions to confirm

Carried forward — the last four came out of the "BGP routing with VRF tooling"
and NVA detail in the design summary and have not been answered.

- [x] HA pair of subnet routers? — **yes**, confirmed on a call
- [x] SNAT off? — **yes**, compliance requires untranslated addresses
- [x] FRR? — **yes**
- [ ] **VRF layout** — which VRF does the DC-facing BGP session live in? The
      injection commands change, and `tailscale0` has to be reachable from that
      VRF. `tailscaled` keeps table 52 in the default VRF regardless.
- [ ] **NVA in the data path?** Is it the BGP peer, or does it just forward? Is
      it doing **stateful inspection**? A failover moves the path to a different
      subnet router, and a stateful device that saw the outbound flow via node A
      will drop the return via node B. That is an outage mode independent of
      anything Tailscale does, and it shows up only under test.
- [ ] **Is 4via6 in scope anywhere?** The Oracle discussion mentions node
      attributes for overlapping IP ranges. If that resolves to 4via6, the
      addresses DC hosts target are IPv6 in `fd7a:115c:a1e0::/48`, and the DC
      router needs that prefix routed to the active subnet router over IPv6 BGP.
      The BIRD integration only ever injects `100.64.0.0/10` and has no IPv6
      story; the scripted approach can inject both families.
- [ ] **Are any Azure-side resources subnet-routed rather than native nodes?**
      If so the DC subnet routers need `--accept-routes` plus matching grants,
      and the DC router needs those CIDRs advertised too, not just the CGNAT
      range. The ipsets suggest not, but "landing zone" could include
      non-Tailscale resources.
- [ ] **Does `autoApprovers` cover the DC CIDRs for both HA members?** See above
      — this is the one that silently makes a standby ineligible for promotion.
- [ ] **Stateful filtering on the subnet routers.** SNAT-off changes what the
      filter sees compared to the default most deployments run. Verify
      explicitly in their build.
- [ ] **Which side initiates** DC ↔ Azure sessions, for the grant question
      above.
