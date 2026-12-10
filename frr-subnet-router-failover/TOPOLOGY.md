# Lab topology and worked values

The validation lab for `tailscale-frr-primary`, in AWS `us-west-2`. Every
address, ASN and hostname in this repository comes from this setup — it is a
record of something that actually ran, not a template. Adapt it to your own
environment rather than copying it.

Diagrams are [Mermaid](https://mermaid.js.org/), which GitHub and GitLab render
natively. An ASCII version follows for plain-text viewers.

---

## 1. Topology

```mermaid
flowchart TB
    subgraph TAILNET["TAILNET"]
        C["Tailnet clients<br/>100.64.0.0/10"]
    end

    subgraph PAIR["HA SUBNET ROUTER PAIR — 172.16.0.0/27"]
        R1["subnet-router-alpha<br/>172.16.0.28 · AS 65002<br/>tailnet 100.68.42.111<br/>— elected PASSIVE, tag 200 —"]
        R2["subnet-router-beta<br/>172.16.0.23 · AS 65003<br/>tailnet 100.66.105.20<br/>— elected PRIMARY, tag 100 —"]
    end

    subgraph DC["DATA CENTRE — 172.31.16.0/20"]
        A["core<br/>172.31.31.155 · AS 65000"]
        H["test host, no Tailscale<br/>172.31.16.190"]
    end

    C <-.->|"tailscale0<br/>advertises 172.31.16.0/20"| R1
    C <-.->|"tailscale0<br/>advertises 172.31.16.0/20"| R2

    R1 <-->|"gre1 · 169.254.100.2 ↔ 169.254.100.1 · gre1<br/>eBGP 65002 ↔ 65000 · timers 3 9"| A
    R2 <-->|"gre1 · 169.254.100.6 ↔ 169.254.100.5 · gre2<br/>eBGP 65003 ↔ 65000 · timers 3 9"| A

    A <--> H

    classDef primary fill:#1f6f43,stroke:#0d3d24,color:#ffffff
    classDef passive fill:#5a5f6a,stroke:#33373f,color:#ffffff
    classDef core fill:#1e4e79,stroke:#123050,color:#ffffff
    class R2 primary
    class R1 passive
    class A core
```

> **Why "alpha" and "beta" rather than "primary" and "standby".** The roles are
> elected by Tailscale and they move. At the moment this snapshot was taken
> `beta` was the elected primary and `alpha` was passive — it could equally be
> the other way round tomorrow, with no configuration change. Naming a node
> after a role guarantees the name will eventually be a lie, so the hostnames
> here are neutral labels and the role is read from the tag, never inferred
> from the name.

### ASCII equivalent

```
                       TAILNET
                       clients at 100.64.0.0/10
                                  │
                 ┌────────────────┴─────────────────┐
                 │ tailscale0                       │ tailscale0
                 │ advertises 172.31.16.0/20        │ advertises 172.31.16.0/20
      ┌──────────┴───────────┐          ┌───────────┴──────────┐
      │ subnet-router-alpha  │          │ subnet-router-beta   │
      │ 172.16.0.28          │          │ 172.16.0.23          │
      │ AS 65002             │          │ AS 65003             │
      │ tailnet 100.68.42.111│          │ tailnet 100.66.105.20│
      │ >> PASSIVE  tag 200  │          │ >> PRIMARY  tag 100  │
      └──────────┬───────────┘          └───────────┬──────────┘
         gre1    │ 169.254.100.2            gre1    │ 169.254.100.6
                 │   ↕ eBGP 65002↔65000             │   ↕ eBGP 65003↔65000
         gre1    │ 169.254.100.1            gre2    │ 169.254.100.5
      ┌──────────┴──────────────────────────────────┴──────────┐
      │                     core router                        │
      │                172.31.31.155   AS 65000                │
      │         originates 172.31.16.0/20 into BGP             │
      └───────────────────────────┬────────────────────────────┘
                                  │
                        DC subnet 172.31.16.0/20
                        test host  172.31.16.190
```

> **Interface naming is asymmetric.** Both subnet routers call their tunnel
> `gre1`. On the core they are `gre1` (to alpha) and `gre2` (to beta). So
> "gre1" means different links depending on which box you are logged into.

---

## 2. The two directions are decided independently

This is the whole reason the agent exists.

```mermaid
flowchart LR
    subgraph D1["DC → tailnet — decided by BGP"]
        X1["host in<br/>172.31.16.0/20"] --> X2["core picks best path<br/>for 100.64.0.0/10"] --> X3["whichever router<br/>has local-pref 200"]
    end

    subgraph D2["tailnet → DC — decided by Tailscale"]
        Y1["tailnet client"] --> Y2["control plane's<br/>elected primary<br/>for 172.31.16.0/20"] --> Y3["that node forwards<br/>over its GRE tunnel"]
    end
```

Nothing ties these two together on its own. The agent's job is to make the BGP
decision follow the Tailscale decision, so both directions land on the same
node. With `--snat-subnet-routes=false` the DC sees real tailnet source
addresses, so a disagreement produces asymmetric paths that stateful devices in
the path will drop.

---

## 3. How a role becomes a routing preference

```mermaid
flowchart TD
    TS["Tailscale control plane<br/>elects ONE primary per advertised prefix"]

    TS -->|".Self.PrimaryRoutes contains 172.31.16.0/20"| AG1["agent on beta<br/>ts_role() = primary"]
    TS -->|".Self.PrimaryRoutes is null"| AG2["agent on alpha<br/>ts_role() = passive"]

    AG1 --> S1["vtysh:<br/>ip route 100.64.0.0/10 tailscale0 tag 100"]
    AG2 --> S2["vtysh:<br/>ip route 100.64.0.0/10 tailscale0 tag 200"]

    S1 --> RM1["route-map TS-ROLE on beta<br/>community 65000:100<br/>metric 100"]
    S2 --> RM2["route-map TS-ROLE on alpha<br/>community 65000:200<br/>metric 200<br/>TS-OUT prepends 65002 x3"]

    RM1 --> CORE["core<br/>route-map FROM-TS-RTR in"]
    RM2 --> CORE

    CORE --> B1["65000:100 → local-pref 200<br/>BEST PATH — traffic uses gre2"]
    CORE --> B2["65000:200 → local-pref 100<br/>installed backup, no traffic"]

    classDef win fill:#1f6f43,stroke:#0d3d24,color:#ffffff
    classDef lose fill:#5a5f6a,stroke:#33373f,color:#ffffff
    class AG1,S1,RM1,B1 win
    class AG2,S2,RM2,B2 lose
```

The passive path is **advertised and installed**, just not preferred. That is
what makes failover a best-path recomputation rather than a route installation,
and why the prefix is never absent from the core's table during a transition.

**Communities are `65000:*` — the core's ASN, not the router's.** Each router
prepends *its own* ASN, because this lab gave the pair distinct ASNs. A shared
ASN works too; pick one convention and apply it in all three configurations.

---

## 4. Value reference

| | core | `alpha` | `beta` |
|---|---|---|---|
| **Elected role in this snapshot** | — | **passive** | **primary** |
| Underlay address | `172.31.31.155` | `172.16.0.28/27` | `172.16.0.23/27` |
| ASN | `65000` | `65002` | `65003` |
| Tunnel interface | `gre1`→alpha, `gre2`→beta | `gre1` | `gre1` |
| Tunnel inner address | `169.254.100.1`, `169.254.100.5` | `169.254.100.2` | `169.254.100.6` |
| `CORE_PEER` | n/a | `169.254.100.1` | `169.254.100.5` |
| Tailnet address | none | `100.68.42.111` | `100.66.105.20` |
| `LOCAL_ROUTES` | n/a | `172.31.16.0/20` | `172.31.16.0/20` |
| `ADVERTISE` | n/a | `100.64.0.0/10` | `100.64.0.0/10` |
| Static route tag | n/a | `200` | `100` |
| Community emitted | n/a | `65000:200` | `65000:100` |
| AS-path prepend | n/a | `65002` ×3 | none while primary |
| Local-pref at core | n/a | `100` | `200` (best) |
| Tailscale version | n/a | `1.104.5` | `1.107.93` (unstable track) |
| `REVERSE_HEALTH` | n/a | `0` | `0` |
| FRR config in this repo | `frr.conf.core` | `frr.conf.alpha` | `frr.conf.beta` |

Other values worth knowing:

| Item | Value | Note |
|---|---|---|
| DC prefix | `172.31.16.0/20` | the core's **subnet**, not the VPC — which is why BGP can originate the `/20` and not `172.31.0.0/16` |
| Test host, no Tailscale | `172.31.16.190` | proves DC-side reachability |
| Core's loopback stand-in | `172.31.31.200` | the core's own `.155` is unreachable from the tailnet, see below |
| Underlay pin | `172.31.31.155/32 via 172.16.0.1 dev ens5` | on **both** subnet routers |
| BGP timers | `3 9` | the hold timer is the detection floor without BFD |
| `bfdd` | not running | so abrupt link failure is detected in ~9 s, not ~900 ms |
| FRR | `quay.io/frrouting/frr:10.4.5`, container `frr`, host netns | hence `VTYSH="docker exec frr vtysh"` |
| Kernel | `ip_forward=1`, `rp_filter=2` on all interfaces | see `99-tailscale-subnet-router.conf` |
| Tailscale prefs | `NoSNAT: true`, `NoStatefulFiltering: true` | both required for this topology |

### Why the underlay pin exists

`172.31.31.155` — the core's own address, and the remote end of both GRE
tunnels — sits **inside** `172.31.16.0/20`, which both subnet routers learn
from the core *over those tunnels*. Without a more specific route, each
tunnel's outer destination would resolve through the tunnel itself and the
whole thing collapses.

Hence the `/32` pinned to the underlay on both routers. The side effect is that
the core's `.155` is not reachable from the tailnet at all, which is why
reachability tests use the `172.31.31.200` loopback instead.

**Any tunnelled design has this failure mode.** Check whether your IPsec or GRE
peer address could be learned over the tunnel it establishes, and if so pin it
— persistently, in your network configuration, not with a bare `ip route add`.

---

## 5. What is specific to this lab

These were reasonable choices for a test rig. Decide each one for yourself
rather than inheriting it:

| Lab choice | Why it was fine here | Decide for yourself |
|---|---|---|
| FRR in Docker, host netns | quick to rebuild | native FRR needs only `VTYSH="vtysh"` |
| GRE tunnels | simplest thing that carries eBGP | route-based IPsec behaves identically; policy-based does not |
| Distinct ASNs `65002`/`65003` | made each path identifiable | a shared ASN also works; the prepend clause must match |
| `100.64.0.0/10` originated into the DC | nothing else used it | RFC 6598 space, commonly used by carriers for CGNAT — check first |
| One prefix in `LOCAL_ROUTES` | single DC subnet | **required**: Tailscale elects per-prefix, so several prefixes can split the pair |
| `REVERSE_HEALTH=0` | staged commissioning; untested | enable it and run Test 5 in `AGENT-GUIDE.md` |
| No MSS clamping | PMTUD works inside a VPC | add a clamp wherever ICMP may be filtered |
| No inbound BGP filter on the routers | the core sends exactly one prefix | a real core must be filtered |
| `bfdd` disabled | not needed to prove the mechanism | enable if your core supports it; Azure VPN Gateway does not |
| Mismatched Tailscale versions | it was a lab | pin versions and disable auto-update on an HA pair |

See `AGENT-GUIDE.md` §9 for the full adaptation checklist.
