# Lab topology and worked values

The validation lab for `tailscale-frr-primary`, in AWS `us-west-2`. Every
address here is a **real value from a working setup** — use it to read the
configuration files, not to copy into your own.

Diagrams are [Mermaid](https://mermaid.js.org/), which GitHub and GitLab render
natively. An ASCII version follows for plain-text viewers.

---

## 1. Topology

```mermaid
flowchart TB
    subgraph TAILNET["TAILNET — tail495209.ts.net"]
        C["Tailnet clients<br/>100.64.0.0/10"]
    end

    subgraph PAIR["HA SUBNET ROUTER PAIR — 172.16.0.0/27"]
        R1["node .28<br/>name: subnet-router-us-west-2-primary<br/>172.16.0.28 · AS 65002<br/>tailnet 100.68.42.111<br/>— elected PASSIVE, tag 200 —"]
        R2["node .23<br/>name: subnet-router-us-west-2-failover<br/>172.16.0.23 · AS 65003<br/>tailnet 100.66.105.20<br/>— elected PRIMARY, tag 100 —"]
    end

    subgraph DC["DATA CENTRE — 172.31.16.0/20"]
        A["A — core router<br/>172.31.31.155 · AS 65000"]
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

> **The names lie, deliberately.** `.28` is called `…-primary` and `.23` is
> called `…-failover`, but at the moment of capture `.23` was the elected
> primary. Hostnames are static labels; roles are elected by Tailscale and move.
> Never infer the role from the name — read the tag.

### ASCII equivalent

```
                       TAILNET   tail495209.ts.net
                       clients at 100.64.0.0/10
                                  │
                 ┌────────────────┴─────────────────┐
                 │ tailscale0                       │ tailscale0
                 │ advertises 172.31.16.0/20        │ advertises 172.31.16.0/20
      ┌──────────┴───────────┐          ┌───────────┴──────────┐
      │ node .28             │          │ node .23             │
      │ 172.16.0.28          │          │ 172.16.0.23          │
      │ AS 65002             │          │ AS 65003             │
      │ tailnet 100.68.42.111│          │ tailnet 100.66.105.20│
      │ name: ...-primary    │          │ name: ...-failover   │
      │ >> PASSIVE  tag 200  │          │ >> PRIMARY  tag 100  │
      └──────────┬───────────┘          └───────────┬──────────┘
         gre1    │ 169.254.100.2            gre1    │ 169.254.100.6
                 │   ↕ eBGP 65002↔65000             │   ↕ eBGP 65003↔65000
         gre1    │ 169.254.100.1            gre2    │ 169.254.100.5
      ┌──────────┴──────────────────────────────────┴──────────┐
      │                   A — DC core router                   │
      │                172.31.31.155   AS 65000                │
      │         originates 172.31.16.0/20 into BGP             │
      └───────────────────────────┬────────────────────────────┘
                                  │
                        DC subnet 172.31.16.0/20
                        test host  172.31.16.190
```

> **Interface naming is asymmetric.** Both routers call their tunnel `gre1`.
> On A they are `gre1` (to `.28`) and `gre2` (to `.23`). So "gre1" means
> different links depending on which box you are logged into.

---

## 2. The two directions are decided independently

This is the whole reason the agent exists.

```mermaid
flowchart LR
    subgraph D1["DC → tailnet — decided by BGP"]
        X1["host in<br/>172.31.16.0/20"] --> X2["core A<br/>picks best path<br/>for 100.64.0.0/10"] --> X3["whichever router<br/>has local-pref 200"]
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

    TS -->|".Self.PrimaryRoutes contains 172.31.16.0/20"| AG1["agent on .23<br/>ts_role() = primary"]
    TS -->|".Self.PrimaryRoutes is null"| AG2["agent on .28<br/>ts_role() = passive"]

    AG1 --> S1["vtysh:<br/>ip route 100.64.0.0/10 tailscale0 tag 100"]
    AG2 --> S2["vtysh:<br/>ip route 100.64.0.0/10 tailscale0 tag 200"]

    S1 --> RM1["route-map TS-ROLE on .23<br/>community 65000:100<br/>metric 100"]
    S2 --> RM2["route-map TS-ROLE on .28<br/>community 65000:200<br/>metric 200<br/>TS-OUT prepends 65002 x3"]

    RM1 --> CORE["core A<br/>route-map FROM-TS-RTR in"]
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
prepends *its own* ASN, because this lab gave the pair distinct ASNs. The
reference config in `frr.conf.ts-rtr-a1` assumes a shared ASN instead; both work,
but pick one convention and apply it in all three configurations.

---

## 4. Value reference

| | A (core) | node `.28` | node `.23` |
|---|---|---|---|
| Hostname label | — | `…-us-west-2-primary` | `…-us-west-2-failover` |
| **Elected role at capture** | — | **passive** | **primary** |
| Underlay address | `172.31.31.155` | `172.16.0.28/27` | `172.16.0.23/27` |
| ASN | `65000` | `65002` | `65003` |
| Tunnel interface | `gre1`→`.28`, `gre2`→`.23` | `gre1` | `gre1` |
| Tunnel inner address | `169.254.100.1`, `169.254.100.5` | `169.254.100.2` | `169.254.100.6` |
| `CORE_PEER` | n/a | `169.254.100.1` | `169.254.100.5` |
| Tailnet address | none | `100.68.42.111` | `100.66.105.20` |
| `LOCAL_ROUTES` | n/a | `172.31.16.0/20` | `172.31.16.0/20` |
| `ADVERTISE` | n/a | `100.64.0.0/10` | `100.64.0.0/10` |
| Static route tag | n/a | `200` | `100` |
| Community emitted | n/a | `65000:200` | `65000:100` |
| Local-pref at A | n/a | `100` | `200` (best) |
| Tailscale version | n/a | `1.104.5` | `1.107.93` (unstable track) |
| `REVERSE_HEALTH` | n/a | `0` | `0` |

Other values worth knowing:

| Item | Value | Note |
|---|---|---|
| Tailnet | `tail495209.ts.net` | |
| DC prefix | `172.31.16.0/20` | A's **subnet**, not the VPC — which is why BGP can originate the `/20` and not `172.31.0.0/16` |
| Test host, no Tailscale | `172.31.16.190` | proves DC-side reachability |
| A's loopback stand-in | `172.31.31.200` | A's own `.155` is unreachable from the tailnet, see below |
| Underlay pin | `172.31.31.155/32 via 172.16.0.1 dev ens5` | on **both** routers |
| BGP timers | `3 9` | hold timer is the detection floor without BFD |
| `bfdd` | not running | so abrupt link failure is detected in ~9 s, not ~900 ms |
| FRR | `quay.io/frrouting/frr:10.4.5`, container `frr`, host netns | so vtysh is `docker exec frr vtysh` |

### Why the underlay pin exists

`172.31.31.155` — A's own address, and the remote end of both GRE tunnels —
sits **inside** `172.31.16.0/20`, which both routers learn from A *over those
tunnels*. Without a more specific route, each tunnel's outer destination would
resolve through the tunnel itself and the whole thing collapses.

Hence the `/32` pinned to the underlay on both routers. The side effect is that
A's `.155` is not reachable from the tailnet at all, which is why reachability
tests use the `172.31.31.200` loopback instead.

**Any tunnelled design has this failure mode.** Check whether your IPsec or GRE
peer address could be learned over the tunnel it establishes, and if so pin it
— persistently, in your network configuration, not with a bare `ip route add`.

---

## 5. What is lab-specific

Do not carry these into a production design without deciding on them:

| Lab choice | Why it was fine here | Decide for yourself |
|---|---|---|
| FRR in Docker, host netns | quick to rebuild | native FRR needs only `VTYSH="vtysh"` |
| GRE tunnels | simplest thing that carries eBGP | route-based IPsec behaves identically; policy-based does not |
| Distinct ASNs `65002`/`65003` | made each path identifiable | a shared ASN also works; the prepend clause must match |
| `100.64.0.0/10` originated into the DC | nothing else used it | RFC 6598 space, commonly used by carriers for CGNAT — check first |
| One prefix in `LOCAL_ROUTES` | single DC subnet | **required**: Tailscale elects per-prefix, so several prefixes can split the pair |
| `REVERSE_HEALTH=0` | staged commissioning; untested | enable it and run Test 5 in `AGENT-GUIDE.md` |
| No MSS clamping | PMTUD works in a VPC | add a clamp wherever ICMP may be filtered |
| No inbound BGP filter on the routers | A sends exactly one prefix | a real core must be filtered |
| `bfdd` disabled | not needed to prove the mechanism | enable if your core supports it; Azure VPN Gateway does not |

See `AGENT-GUIDE.md` §9 for the full adaptation checklist.
