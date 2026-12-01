# Accessing internal apps from your own device

You're being given access to an internal application at **https://hello.conal.test**
from your own laptop. There's no VPN client to configure and no company device to carry.

Four steps, about five minutes.

---

## 1. Install Tailscale

Download from **https://tailscale.com/download** — macOS, Windows, Linux, iOS and Android
are all supported. Install it like any other app.

## 2. Sign in

Open Tailscale and sign in with the identity you were told to use (the email the invitation
was sent to). You'll be prompted to authenticate with your own identity provider — we never
see your password.

After signing in, **your device will show as waiting for approval.** That's expected. An
administrator has to approve it before it can reach anything. Ping whoever sent you this.

## 3. Install the certificate

You'll be sent a file called `conal-test-ca.crt` and a fingerprint, separately.

**Before you install it, verify the fingerprint over a different channel than the one the
file arrived on** — a call, a different messaging app. Installing a root certificate means
your device will trust certificates signed by whoever holds that key, so this check matters
and you're right to insist on it.

```bash
# macOS / Linux — confirm this matches the fingerprint you were read
openssl x509 -in conal-test-ca.crt -noout -fingerprint -sha256
```

Then install it:

- **macOS** — double-click the file, pick the **login** keychain (not System), find
  `conal.test Demo Root CA`, open it, expand **Trust**, set *Secure Sockets Layer (SSL)*
  to **Always Trust**.
- **Windows** — right-click → *Install Certificate* → **Current User** → *Place all
  certificates in the following store* → **Trusted Root Certification Authorities**.
- **Linux (Debian/Ubuntu)** —
  `sudo cp conal-test-ca.crt /usr/local/share/ca-certificates/ && sudo update-ca-certificates`
- **Firefox** keeps its own trust store: *Settings → Privacy & Security → Certificates →
  View Certificates → Authorities → Import*, and tick *Trust this CA to identify websites*.

This certificate authority only ever signs names under `conal.test`, which is a
[reserved domain](https://www.rfc-editor.org/rfc/rfc6761#section-6.2) that cannot exist on
the public internet. It cannot be used to impersonate a real website you visit.

To remove it later, delete it from the same place you installed it.

## 4. Open the app

With Tailscale connected:

**https://hello.conal.test**

That's it. No proxy settings, no port forwards, no `/etc/hosts` edits.

---

## What's actually happening

Your laptop joins a private network (a "tailnet"). Tailscale tells your device that anything
ending in `conal.test` should be looked up by a name server inside the cluster, which answers
with a private `100.x.x.x` address. Your browser connects to that address over an encrypted
WireGuard tunnel, direct to the cluster, and a gateway there routes you to the right app by
hostname.

The application is not on the public internet. It has no public address and no open firewall
port. The only route to it is the tunnel from your approved device.

---

## What we can and can't see

Worth being clear about, since this is your own machine.

**We can see:** that your device is connected, its name, OS and Tailscale version, and which
internal services it connected to. Connection metadata, essentially.

**We cannot see:** anything else on your device — your files, your other applications, your
browsing outside `conal.test`. Tailscale is not device management. There is no agent
inspecting your disk, and installing this does not give us administrative control.

**Traffic routing:** only traffic to `conal.test` goes through the tunnel. Your normal
internet traffic takes its usual path and is not routed through us.

**Your access is scoped.** Your device is permitted to reach exactly one gateway, on web
ports only, plus the name server that resolves `conal.test`. It cannot reach the cluster's
control plane, the underlying servers, the cloud network, or any other device on the tailnet.
That's enforced centrally, not on your machine.

You can disconnect at any time from the Tailscale menu, and uninstalling removes your device's
access entirely.

---

## If it doesn't work

| Symptom | Likely cause |
|---|---|
| Browser can't find the server | Tailscale disconnected, or your device isn't approved yet |
| "Not secure" / certificate warning | Step 3 incomplete, or you're in Firefox and imported it only to the OS store |
| Page hangs, no error | Your access grant isn't in place yet — contact your administrator |
| Works, then stops after a while | Your sign-in key expired; reopen Tailscale and sign in again |

Run `tailscale status` in a terminal and send the output along with any support request.
