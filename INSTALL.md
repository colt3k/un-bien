# Install

For anyone who cloned **this** repo and wants the setup it is written for: the
browser client driving a pi session on this machine, over a relay you host, with
everything built from this checkout.

```
browser / phone ──► relay (:3000) ──► launcher ──► pi session
```

Three pieces run, and all three come from this checkout: the **relay** (an OS
service), the **launcher** daemon (starts sessions on this machine), and the
**browser client**. Pairing is what connects your phone to them.

> **One screen?** [`RUNBOOK.md`](RUNBOOK.md) is the short lane: prerequisites
> checklist, the single command, pairing, and a troubleshooting table. This file
> is the long form.

---

## Prerequisites

`./scripts/setup-from-clone.sh doctor` checks every one of these and names what
is missing, so you can read this table while it complains.

| Need                     | Why                              | Get it                                                                                                                                                                                                     | Check              |
| ------------------------ | -------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ |
| **pi**                   | the sessions this drives         | npm package, not in Homebrew:<br>`npm install -g --ignore-scripts @earendil-works/pi-coding-agent`                                                                                                         | `pi list`          |
| **Node 20+**             | everything JavaScript            | `brew install node` — or [nodejs.org](https://nodejs.org)                                                                                                                                                  | `node --version`   |
| **Rust (`cargo`) 1.85+** | the relay is Rust                | `brew install rust`, **or** rustup: `brew install rustup` then `rustup default stable` (that formula installs the toolchain _manager_ — you still need a toolchain), **or** [rustup.rs](https://rustup.rs) | `cargo --version`  |
| **tmux**                 | the remote-launch backend        | `brew install tmux` (Linux: `sudo apt install tmux`)                                                                                                                                                       | `tmux -V`          |
| **Tailscale** (optional) | access from outside your network | `brew install --cask tailscale` — or [tailscale.com](https://tailscale.com)                                                                                                                                | `tailscale status` |

**pnpm: do not `brew install pnpm`.** The workspace pins `pnpm@11.13.1` in
`package.json`, Homebrew's is a newer major, and a mismatched version rewrites
the lockfile behind your back. You also do not need it: the setup script
resolves pnpm as `PATH` → `corepack` → `npx pnpm@11.13.1`. If you want it on your
PATH yourself, match the pin — `npm install -g pnpm@11.13.1` (or `corepack
enable`, if your Node still ships corepack).

**tmux** is the one that changes what you can do without noticing: pairing and
watching sessions work without it, but launching a _new_ session from the phone
will not.

**Tailscale is optional.** The phone can reach this machine by LAN address — a
`<machine>.local` name works, and `allowedHosts` already includes `.local`
because mDNS names are not IPs. A mesh VPN only buys you access from outside
your network. No `jq` is needed anywhere; anything JSON-shaped is parsed with
node, which is already required.

Run the setup from a **normal login shell**, not a sparse one: the service units
embed the `node` and `PATH` of the shell that installs them. This matters most
for rustup, whose shims live in `~/.cargo/bin` — the setup script also looks in
`~/.cargo/bin` and `~/.rustup/toolchains/*/bin`, but a shell that has neither on
PATH will not find a `cargo` you installed ten minutes ago.

On **Linux**, the services are `systemd --user` units, which need a real user
session. For an always-on box, turn on lingering first
(`sudo loginctl enable-linger $(id -un)`); the setup checks this and tells you.

---

## Run it

```sh
./scripts/setup-from-clone.sh
```

Five steps, each of which checks before it writes — running it twice is a no-op,
not a duplicate:

1. `pnpm install` across the workspace.
2. Build `extension/dist`, `launcher/dist`, `web-client/dist`.
3. `pi install ./extension` — **this checkout becomes the package pi loads.**
4. Relay: `cargo build --release`, copied to `~/.cargo/bin/unbien-relay`, then
   registered as a service — `~/Library/LaunchAgents/com.georgeharker.unbien.relay.plist`
   on macOS, `~/.config/systemd/user/unbien-relay.service` on Linux. The unit
   points at that copy, never at `relay/target/`.
5. Launcher daemon: `node extension/dist/index.js install launcher`, which runs
   this checkout's `dist/` — one build, so pi and the daemon can never drift
   apart.

Then it serves the built client on **`http://localhost:4173`**.

```sh
./scripts/setup-from-clone.sh --dev        # Vite dev server on :5173 instead
./scripts/setup-from-clone.sh --no-run     # set up, don't serve
./scripts/setup-from-clone.sh --dry-run    # print the plan, change nothing
./scripts/setup-from-clone.sh doctor       # read-only state report, safe any time
```

Use the served `:4173` build on a phone. `:5173` is not restricted — the dev
server works from a phone too (pairing over plain `http`, a LAN address or a
`<machine>.local` name), and on the laptop you are editing it is what you want,
since it hot-reloads instead of asking you to rebuild. The cost shows up on
mobile: the dev server's HMR socket drops on a network blip or a backgrounded
tab, and the page full-reloads. Nothing is lost — the session lives on the relay,
and the transcript comes back — but it looks exactly like losing it, which is
worth knowing before you debug a phone problem from a reload.

Three things the script will not do:

- **Pair a device.** `/unbien pair` prints a single-use code inside a pi session;
  a script printing that code is a script deciding who gets a device.
- **Choose your relay URL or launch directories.** Only you know which folders
  the phone may start sessions in.
- **Turn on TLS.** `scripts/https.sh on` writes `tailscale serve` handlers, which
  is a decision about your public edge, not a build step. The script prints the
  pointer when it sees a tailnet — see **Serving over https** below.

If `doctor` reports a copy of the extension installed outside this checkout,
remove it (`npm uninstall -g @geohar/un-bien`). The install commands delegate to
a global copy, so the services would run that instead — a silent downgrade to
whatever version is sitting in the global prefix.

---

## Pair the phone

1. Open the client — `http://localhost:4173` here, or
   `http://<machine>.local:4173` / your tailnet name from the phone.
2. In a pi session **on this machine**: `/unbien pair` → a single-use code and QR.
3. In the client's **Pair a machine** drawer: paste the code (or scan the QR),
   relay URL `http://<this-machine>:3000`, name the device, tap Pair.
4. Sessions and machines appear in the group. Tap a session to attach.

The code is single-use and short-lived — re-run `/unbien pair` if it expires.
Do not port-forward `:3000` to the internet; the relay sees routed plaintext.
Pairing over plain `http` on a LAN is fine (Ed25519 does not need a secure
context).

---

## Which folders the phone may start sessions in

`~/.pi/agent/extensions/un-bien.json`:

```json
{
  "relay": "http://<this-machine>:3000",
  "defaults": { "allow_remote_launch": true },
  "launch": { "dirs": ["/Users/you/dev/myapps"] }
}
```

`dirs` is an allow-list (nested paths count) and it is **consulted fresh per
launch request** — the file is re-read each time, so edits apply without
restarting pi. Absent or `"*"` means **any folder is launchable**, which is the
default; narrow it rather than relying on nothing being set. Whether launch is
enabled at all is the per-folder `allow_remote_launch` flag — `dirs` narrows
where within that.

---

## Serving over https (optional)

Plain `http` is a supported end state, not a broken one: pairing is Ed25519 from
`@noble`, not WebCrypto, so a non-secure origin does not lock you out. What `http`
costs you is the live camera — `getUserMedia` is a secure-context API, so on plain
`http` the QR viewfinder is not denied, it is **absent**, and pairing by scan
becomes "photograph the terminal, upload the photo".

On a tailnet box, https is one command:

```sh
./scripts/https.sh on        # 443 -> 4173 (page), 3443 -> 3000 (relay)
./scripts/https.sh status    # what is served, and the URLs to paste
./scripts/https.sh off       # removes exactly what `on` added — never `serve reset`
```

`tailscale serve` terminates TLS with the node's own `.ts.net` certificate, which
every device already on the tailnet trusts: no warning page, no CA to install on a
phone. Vite holds no key and the relay never learns TLS — termination is the edge's
job.

**And the page has to be running.** serve points `:443` at `:4173` but does not start
Vite. With nothing listening there the URL still answers, as a `502` with no body and
no `Content-Type` — and WebKit, refusing to render non-HTML, hands that to the tablet
as a downloaded `document.txt` rather than an error page. So an unstarted (or
rebooted-away) preview looks like a broken phone. Install it as a user service:

```sh
./scripts/web-service.sh install   # up at boot, restarted when killed
./scripts/web-service.sh status    # running? serving HTML? supervised?
```

**The one thing to know:** an `https` page cannot open a `ws://` socket, so the
client defaults the relay box to **`wss://<host>:3443`** rather than `:3000`. That
number lives in two places that must agree — `scripts/https.sh` and
`web-client/src/framing.ts` — and `scripts/https.test.sh` fails if they drift,
because the failure is a client dialing a port nothing listens on.

Off a tailnet, `./scripts/https.sh mkcert` is the fallback: a local CA cert plus a
`socat` front. A self-signed cert on iOS means a profile install plus the
Certificate Trust Settings toggle nobody finds, which is why that path is the
fallback and not the default.

---

## Prove it works

```sh
curl -s localhost:3000/health            # relay up
pi list                                  # extension resolves into this checkout
./scripts/relay-service.sh status        # running/stopped, and which binary it runs
./scripts/setup-from-clone.sh doctor     # ports, relay, URLs, what is missing
```

---

## Day to day

```sh
web-client/scripts/start.sh preview      # serve the built client (:4173)
web-client/scripts/start.sh dev          # Vite with HMR (:5173)
web-client/scripts/start.sh doctor       # ports + relay + URLs
./scripts/relay-service.sh status        # service state and version
```

Logs live in `~/.local/state/un-bien/` — `relay.log`, `launcher.log`; on Linux
also `journalctl --user -u unbien-relay.service`.

**Update:** `git pull && ./scripts/setup-from-clone.sh`. It rebuilds and repoints
the services at the new build — the relay binary in `~/.cargo/bin` is replaced,
and the previous service unit is kept as a `.bak-*` copy beside the new one.

**Who is paired:** `./scripts/revoke-peer.sh audit` lists every device that can
see this machine's rooms, with the evidence for whether each key can ever connect
again. Revoking is a real security action, so it gates on that rather than on how
old the row looks.

**Who is connected:** `./scripts/revoke-peer.sh status` shows each paired device
with its last authentication and whether that connection is still live. It
reports `unknown` rather than `absent` when the evidence runs out — logs rotate,
socket ports are ephemeral, and NAT collapses several devices onto one address.

---

## Reading further

| Want                                               | Read                                             |
| -------------------------------------------------- | ------------------------------------------------ |
| From clone to running, one screen                  | [`RUNBOOK.md`](RUNBOOK.md)                       |
| What each setup step is for, fixing a step by hand | [`docs/from-clone.md`](docs/from-clone.md)       |
| Using the client day to day                        | [`web-client/USAGE.md`](web-client/USAGE.md)     |
| Every config key and environment variable          | [`docs/env-vars.md`](docs/env-vars.md)           |
| Pairing, privacy and the trust model               | [`docs/privacy.md`](docs/privacy.md)             |
| A second machine's relay (federation)              | [`docs/relay-peering.md`](docs/relay-peering.md) |
