# How to make BGP follow Tailscale subnet router failover, with FRR

A short, practical guide. Roughly 30 minutes to install, plus a failover test.

> **There is a faster design.** This guide builds the two-state version, matching
> what Tailscale's BIRD integration does: the standby advertises nothing, so
> between the old primary withdrawing and the new one being promoted, the range
> is unreachable. Measured in our lab: **~16 s with no route at all**.
>
> [HOWTO-THREE-STATE.md](HOWTO-THREE-STATE.md) has the standby advertise at a
> worse preference instead, so the datacentre router holds a pre-installed
> backup path. Same lab, same test: **~2.1 s, with no window where the range is
> unreachable** — because the switch happens on withdrawal rather than waiting
> for Tailscale's election.
>
> The trade is on the datacentre router. This guide needs at most one filter line
> there; the three-state design needs an inbound route-map that sets
> local-preference from a community. **Use this guide if you cannot change policy
> on that router**, or if ~16 s of unreachability is acceptable. Otherwise use
> the other one.

## What this does and why you need it

You have two Tailscale subnet routers in an HA pair. Tailscale elects one as
**primary** and sends all tailnet traffic to it. If that node fails, Tailscale
promotes the other one.

Your datacentre router does not know any of this happened, so it keeps sending
return traffic to the node that is no longer primary, and the traffic is
dropped.

This guide installs a small service on each subnet router that watches
Tailscale's election and announces the Tailscale address range
(`100.64.0.0/10`) into BGP **only while that node is the active one**. Your
datacentre router then always learns the route from whichever subnet router is
currently serving traffic.

Tailscale does this natively for BIRD. There is no FRR equivalent, which is why
you install it yourself. It is about 40 lines of shell.

## Where everything goes

```
    ┌──────────────────────────┐
    │  Datacentre router       │   Step 2 only (one filter line, if you
    │  (any BGP speaker)       │   filter inbound routes at all)
    └────────┬────────┬────────┘
             │  BGP   │  BGP
      ┌──────┴───┐ ┌──┴───────┐
      │ Subnet   │ │ Subnet   │   Steps 3, 4 and 5 on BOTH of these
      │ router 1 │ │ router 2 │
      └──────────┘ └──────────┘
```

Everything you install goes on the **two subnet routers**. Both get identical
files. The datacentre router needs at most one line of config.

| What | Where | Which machines |
|---|---|---|
| `jq` package | from your package manager | both subnet routers |
| `ts-bgp-inject` | `/usr/local/sbin/ts-bgp-inject` | both subnet routers |
| `ts-bgp-inject.service` | `/etc/systemd/system/ts-bgp-inject.service` | both subnet routers |
| FRR config additions | `/etc/frr/frr.conf` | both subnet routers |
| Inbound filter line | your BGP config | datacentre router (only if you filter) |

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
treating them as an HA pair. Fix that first — there is nothing to fail over.
The usual cause is that the two nodes advertise slightly different route lists,
or that the standby's routes were never approved.

Install `jq` if missing:

```bash
dnf install -y jq      # RHEL / Amazon Linux
apt install -y jq      # Debian / Ubuntu
```

## Step 1 — Fill in your values

You need four things. Write them down before you start.

| Value | Example | Yours |
|---|---|---|
| Tailscale range to advertise | `100.64.0.0/10` | |
| Your subnet router's BGP ASN | `65001` | |
| Datacentre router's peer IP | `10.10.0.1` | |
| Routes you already advertise | `10.10.0.0/16` | |

> `100.64.0.0/10` is the whole Tailscale address range and is the simplest
> choice. If you have split your tailnet into per-zone ranges with IP pools,
> you can advertise those specific ranges instead — see "Advertising specific
> ranges" at the end.

## Step 2 — FRR configuration

On **each** subnet router, add these lines to `/etc/frr/frr.conf`:

```
ip prefix-list ADV-OUT seq 10 permit 10.10.0.0/16
ip prefix-list ADV-OUT seq 20 permit 100.64.0.0/10
!
router bgp 65001
 address-family ipv4 unicast
  redistribute static
  neighbor 10.10.0.1 prefix-list ADV-OUT out
 exit-address-family
```

Replace the ASN, peer IP, and your existing prefix with your own values. Keep
`seq 20` exactly as shown.

Reload FRR:

```bash
systemctl reload frr
vtysh -c "show ip prefix-list ADV-OUT"
```

> **The most common mistake is leaving out `seq 20`.** Without it, everything
> below works perfectly, the route is installed and redistributed, and then
> silently filtered on its way out. Nothing arrives at the datacentre router
> and there is no error anywhere.

On the **datacentre router**: no configuration is needed unless you filter
inbound routes from the subnet routers. If you do, permit the range:

```
ip prefix-list FROM-SR seq 10 permit 100.64.0.0/10
```

> Do **not** set a local-preference or weight that favours one subnet router
> for this range. Tailscale's election decides which router announces it, and a
> static preference will either do nothing or actively override the failover
> you are trying to build. Preferences on your other routes are fine.

## Step 3 — Install the service script

On **each** subnet router, create `/usr/local/sbin/ts-bgp-inject`:

```bash
#!/bin/bash
# Announce the Tailscale range into BGP while this node is the active
# (primary) subnet router; withdraw it when it is not.

PREFIX="100.64.0.0/10"     # range to advertise
TS_IF="tailscale0"
INTERVAL=2                 # seconds between checks
SETTLE=2                   # matching reads required before acting
VTYSH="vtysh"              # FRR in a container: "docker exec frr vtysh"

want_prev=""; count=0; reported=""

while true; do
  # 1. Ask Tailscale. Advertise only if the daemon is Running AND this node
  #    has been elected primary. Both checks are needed -- see the notes.
  j=$(tailscale status --json 2>/dev/null)
  state=$(echo "$j" | jq -r '.BackendState // "unknown"' 2>/dev/null)
  n=$(echo "$j" | jq -r '.Self.PrimaryRoutes // [] | length' 2>/dev/null)
  if [ "$state" = "Running" ] && [ "${n:-0}" -gt 0 ]; then want=up; else want=down; fi

  # 2. Ignore brief flaps during promotion: require SETTLE identical reads.
  if [ "$want" = "$want_prev" ]; then count=$((count+1)); else count=1; fi
  want_prev="$want"

  if [ "$count" -ge "$SETTLE" ]; then
    # 3. Ask FRR what it is ACTUALLY advertising. Never assume -- read it.
    out=$($VTYSH -c "show ip route static json" 2>/dev/null | sed -n '/{/,$p')

    if echo "$out" | jq -e . >/dev/null 2>&1; then
      if echo "$out" | jq -e --arg p "$PREFIX" 'has($p)' >/dev/null 2>&1; then
        have=up
      else
        have=down
      fi

      # 4. Act only if the two disagree.
      if [ "$want" != "$have" ]; then
        if [ "$want" = up ]; then
          $VTYSH -c "conf t" -c "ip route $PREFIX $TS_IF" -c "end" >/dev/null 2>&1
        else
          $VTYSH -c "conf t" -c "no ip route $PREFIX $TS_IF" -c "end" >/dev/null 2>&1
        fi
      fi

      if [ "$want" != "$reported" ]; then
        logger -t ts-bgp-inject "primary=$want state=$state routes=${n:-0}"
        reported="$want"
      fi
    else
      logger -t ts-bgp-inject "cannot read FRR - taking no action"
    fi
  fi

  sleep "$INTERVAL"
done
```

```bash
chmod +x /usr/local/sbin/ts-bgp-inject
```

Change `PREFIX` if you are advertising something other than the full range, and
`VTYSH` if FRR runs in a container.

## Step 4 — Install the service

On **each** subnet router, create
`/etc/systemd/system/ts-bgp-inject.service`:

```ini
[Unit]
Description=Announce Tailscale range into BGP while this node is primary
After=tailscaled.service frr.service
Wants=tailscaled.service frr.service

[Service]
ExecStart=/usr/local/sbin/ts-bgp-inject
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

Start it:

```bash
systemctl daemon-reload
systemctl enable --now ts-bgp-inject
systemctl status ts-bgp-inject --no-pager
```

## Step 5 — Check it works

On the **active** subnet router:

```bash
vtysh -c "show ip route static"
```

You should see `100.64.0.0/10 ... tailscale0`.

On the **standby** subnet router, the same command should **not** show it.

That difference is the whole point. If both nodes show the route, the service
is not correctly detecting which node is active — check `journalctl -t
ts-bgp-inject` on both.

On the **datacentre router**:

```bash
show bgp ipv4 unicast 100.64.0.0/10
```

Exactly one path, pointing at the active subnet router.

## Step 6 — Test failover

Open three terminals.

**Terminal 1 — datacentre router.** Watch the route:

```bash
while true; do echo "$(date +%T.%3N) $(ip route show 100.64.0.0/10)"; sleep 0.2; done
```

**Terminals 2 and 3 — each subnet router.** Watch the service:

```bash
journalctl -f -t ts-bgp-inject
```

**Now stop Tailscale on the active node:**

```bash
date +%T.%3N; tailscale down
```

Expected sequence:

1. The active node logs `primary=down state=Stopped` and removes the route.
2. Tailscale promotes the standby.
3. The standby logs `primary=up state=Running` and adds the route.
4. Terminal 1 shows the next hop change to the other subnet router.

Expect around **15–20 seconds** end to end. Almost all of that is Tailscale's
control plane deciding to promote the standby — the BGP side is effectively
instant, and your BGP sessions stay up throughout.

Bring it back:

```bash
tailscale up
```

> The route will **not** move back. Tailscale's election is not pre-emptive:
> once the standby is promoted it stays primary until it goes away. This is
> normal and is Tailscale's behaviour, not a fault in this setup.

Worth also testing an abrupt failure, which is slower and more realistic:

```bash
date +%T.%3N; systemctl stop tailscaled
```

## Things worth knowing

**Both checks in the script are necessary.** When you run `tailscale down`, the
node stops but still reports its old primary routes indefinitely. A script that
only counts routes would never withdraw, you would end up with both nodes
advertising, and failover would appear to do nothing. Checking `BackendState`
as well is what catches it.

**The script reads FRR rather than remembering what it did.** If FRR restarts,
the route disappears; because the script re-checks every two seconds it simply
puts it back. A script that tracked its own last action would leave the route
withdrawn permanently.

**The route is deliberately not saved.** Do not run `write memory` while this
service is running, and do not put the `ip route 100.64.0.0/10` line in
`frr.conf`. It must not survive a reboot, or a node would come up advertising
before Tailscale has decided whether it is primary.

**Monitor for two bad states**, neither of which is visible from a single node:

- *Neither* node advertising — the range is unreachable from the datacentre.
- *Both* nodes advertising — the detection has failed and traffic may take the
  wrong path.

A simple check on the datacentre router, alerting if the path count is not
exactly 1, covers both.

## Advertising specific ranges instead

If you have divided your tailnet into separate ranges per environment using IP
pools, you can advertise those instead of the whole `100.64.0.0/10`. The
datacentre router can then apply different policy per range.

Change `PREFIX` in the script to a list and loop over it, add a matching
`ip prefix-list ADV-OUT` line for each, and keep the list identical on both
subnet routers.

The same approach works for IPv6 — advertise `fd7a:115c:a1e0::/48` with an
`ipv6 prefix-list` and an `address-family ipv6 unicast` block. Tailscale's
built-in BIRD integration cannot do either of these.

## If something does not work

| Symptom | Check |
|---|---|
| Both nodes show the route | `journalctl -t ts-bgp-inject` on both; confirm `tailscale status --json \| jq '.Self.PrimaryRoutes'` differs between them |
| Neither node shows the route | `systemctl status ts-bgp-inject`; confirm `jq` is installed |
| Route present on the subnet router but not at the datacentre | The `ADV-OUT seq 20` line is missing, or your inbound filter drops it |
| Route never moves on failover | The standby's routes are not approved, so it can never be promoted |
| Route moves but traffic still fails | Check for a stateful firewall between the two — it saw the outbound flow via the old node and will drop replies via the new one |
