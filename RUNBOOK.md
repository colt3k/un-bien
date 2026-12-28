# RUNBOOK — from clone to running, one screen

The short lane. One script builds and runs everything from this checkout; one
pairing connects your phone. [`INSTALL.md`](INSTALL.md) is the long form, and
[docs/from-clone.md](docs/from-clone.md) explains every step if something needs
fixing by hand.

![Component topology](docs/diagrams/topology.svg)

---

## 0. What you need

Run the setup from a **normal login shell** — the service units bake in that
shell's `node` and `PATH`.

- [ ] **macOS or Linux** (services are launchd / `systemd --user`)
- [ ] **Node 20+** — `node --version` — `brew install node`
- [ ] **pi** — `pi list` — `npm install -g --ignore-scripts @earendil-works/pi-coding-agent`
- [ ] **Rust (`cargo`) 1.85+** — `cargo --version` — `brew install rust`, or rustup
      (or skip building: `brew install ./HomebrewFormula/unbien-relay.rb`)
- [ ] **tmux** *(optional)* — `tmux -V` — pairing and watching work without it;
      launching a **new** session from the phone does not
- [ ] **Tailscale** *(optional)* — `tailscale status` — only buys access from
      outside your network, and https
- [ ] **Linux, always-on box?** `sudo loginctl enable-linger $(id -un)` first,
      or the services are down at boot and logout

**Do not `brew install pnpm`.** The workspace pins a version in `package.json`;
the setup script resolves pnpm itself (`PATH` → `corepack` → `npx pnpm@<pin>`).

When in doubt: `./scripts/setup-from-clone.sh doctor` checks every box above and
names what is missing.

---

## 1. The one command

```sh
./scripts/setup-from-clone.sh
```

Five steps, each checking before it writes — running it twice is a no-op, not a
duplicate:

1. `pnpm install` across the workspace
2. Build `extension/dist`, `launcher/dist`, `web-client/dist`
3. `pi install ./extension` — **this checkout becomes the package pi loads**
4. Build the relay, copy it to `~/.cargo/bin`, register it as a service
5. Install the launcher daemon (this checkout's `dist/` — pi and the daemon can
   never drift apart)

Then it serves the built client on **`http://localhost:4173`** and prints the
URLs.

| Variant | When |
| --- | --- |
| `--dev` | you are at the laptop and want HMR (`:5173`) — not on a phone |
| `--no-run` | set up only; print what to run next |
| `--dry-run` | print every command, change nothing |
| `doctor` | read-only state report, safe any time |

It deliberately does **not**: pair a device (a script printing a pairing code
is a script deciding who gets your phone), choose launch directories, or turn
on TLS. Those are the next two sections.

---

## 2. Pair the phone

- [ ] Open the client — `http://localhost:4173` on the machine;
      `http://<machine>.local:4173` or your tailnet name from the phone
- [ ] In a pi session **on this machine**: `/unbien pair` → a single-use code
      and QR
- [ ] In the client: **☰** drawer → **Pair a machine** → paste the code (or
      **scan QR**) — the relay URL is pre-filled — **pair**
- [ ] The paired machine's card lists its sessions → **attach** → the
      transcript renders and keeps up live

The code is single-use and dies 60 seconds after it prints — re-run
`/unbien pair` if it expires. On plain `http` there is no camera API, so
"scan" means *photograph the terminal, upload the photo*; `scripts/https.sh on`
(section 3) gets you the live viewfinder.

---

## 3. Optional, but recommended

- [ ] **https on a tailnet box** — `scripts/https.sh on` puts Tailscale Serve
      in front of both ends (page `:443`, relay `wss://…:3443`), with the
      node's own `.ts.net` certificate — no warning on any device.
      `scripts/https.sh status` prints the exact URLs to paste. The client
      notices an https page and defaults the relay box to `:3443` by itself —
      a secure page cannot open `ws://` at all.
- [ ] **The page surviving reboots** — `scripts/web-service.sh install`
      (launchd / systemd-user). Serve fronts `:4173` but does not *start* it;
      an unstarted page looks like a broken phone (see troubleshooting).
- [ ] **Which folders the phone may launch into** — `launch.dirs` in
      `~/.pi/agent/extensions/un-bien.json` (an allow-list, re-read on every
      launch request); `allow_remote_launch` gates the button per folder.

---

## 4. Prove it works

- [ ] `curl -s localhost:3000/health` → `OK` (the relay)
- [ ] `./scripts/setup-from-clone.sh doctor` → no `FAIL` lines
- [ ] Open the page → the header dot says connected
- [ ] `/unbien pair` → paste → green verdict
- [ ] Attach a room → transcript appears, then send a message → the answer
      streams; **■** appears mid-turn
- [ ] *(images)* 📎 a png/jpg/webp/gif → the agent describes it. If the serving
      model has no vision this 400s — troubleshooting, row 12

Diagnose in this order when something is off:

```sh
curl -s localhost:3000/health          # relay answering?
./scripts/setup-from-clone.sh doctor   # the whole setup, read-only
web-client/scripts/start.sh doctor     # node/pnpm/ports/relay, starts nothing
scripts/https.sh status                # what serve is doing, and the URLs
scripts/web-service.sh status          # page up? serving HTML? supervised?
scripts/relay-service.sh status        # the unit, and where its binary lives
```

---

## 5. When something is wrong

| # | Symptom | Likely cause | Fix |
| - | ------- | ------------ | --- |
| 1 | Opening the page on an iPad/iPhone **downloads `document.txt`** (or shows blank) | nothing is on `:4173` — serve answers 502 with no body, WebKit hands it to QuickLook | `scripts/web-service.sh status`; `web-client/scripts/start.sh preview` |
| 2 | Page loads, relay never connects; header stuck *not connected* | an https page dialing `ws://` (mixed content — blocked before any code runs), relay down, or wrong URL | `scripts/https.sh on`; `curl -s localhost:3000/health`; `start.sh relay up` |
| 3 | Pair verdict red: *token expired* / *not issued by this Pi* | the code is spent or older than 60 s | run `/unbien pair` again |
| 4 | `rooms_check` refused: `unknown_peer` | pairing never completed (or the code expired) | re-pair |
| 5 | Client refuses the socket: *"a different relay"* | the relay keypair changed since you paired — the TOFU pin, working | re-pair against the new key. Never delete `relay-keypair.json` — every client's pin is bound to it |
| 6 | QR scan finds nothing | distance/blur (the terminal QR is small); iPhone HEIC; iOS unloaded the page while the camera was open | get the whole code in frame; Settings → Camera → Formats → **Most Compatible**; or paste a screenshot of the terminal into the code box — same decoder |
| 7 | The page full-reloads by itself on the phone | you are on `dev` (`:5173`) — the HMR socket dropped | use `preview` (`:4173`) |
| 8 | `403` on `http://my-mac.local:5173` | mDNS name in the Host header (not an IP) | use the machine's IP, or a current build (`.local` is in `allowedHosts`) |
| 9 | **new conversation** shows no folders, or no launch button | launcher daemon down, `tmux` missing, `allow_remote_launch` off, or `launch.dirs: []` | `setup-from-clone.sh doctor`; `tail ~/.local/state/un-bien/launcher.log`; check `~/.pi/agent/extensions/un-bien.json` |
| 10 | Launcher gone, `launcher.log` **empty**, `last exit code = 78: EX_CONFIG` | the unit's node path is stale — a `brew upgrade node` deleted the versioned Cellar path it baked | re-run `./scripts/setup-from-clone.sh` (re-snapshots node + PATH) |
| 11 | Relay down until someone logs in (Linux) | `systemd --user` without lingering | `sudo loginctl enable-linger $USER` |
| 12 | Image sent, but the agent errors or answers empty | the **serving model has no vision** — provider 400s *"image input is not supported… serving without vision"*. The wire worked; the model is the failure point | check the provider's model list for its vision flag, or switch models. (HEIC is refused at the picker — row 6) |
| 13 | Two extensions loaded, weird behaviour | a global `npm:@geohar/un-bien` copy next to this checkout — pi loads **both** | `pi remove npm:@geohar/un-bien`; `npm uninstall -g @geohar/un-bien` |
| 14 | Blank tab, console `SyntaxError: Unexpected token '<'`, no 404 anywhere | a missing hashed chunk — a plain `vite build` emptied `dist/` under a live preview | rebuild through `web-client/scripts/build-swap.sh` (`start.sh preview` calls it) |
| 15 | *"Pair requires the relay to be connected"* | the relay is down | `web-client/scripts/start.sh relay up` — or just run `start.sh preview`; it brings the relay up when needed |
| 16 | Port 5173/4173 busy; server refuses to start | `strictPort` — it will not quietly pick another port | `web-client/scripts/start.sh stop` (kills only what **this checkout** started) |

---

## 6. Day to day

```sh
web-client/scripts/start.sh preview     # serve the built client (:4173)
web-client/scripts/start.sh dev         # HMR (:5173) — laptop only
web-client/scripts/start.sh stop        # stop only what this checkout started
git pull && ./scripts/setup-from-clone.sh   # update: rebuild, re-point services
./scripts/revoke-peer.sh audit          # who is paired, with the evidence
```

Logs live in `~/.local/state/un-bien/` — `relay.log`, `launcher.log`
(on Linux also `journalctl --user -u unbien-relay.service`).

---

## 7. Where to go deeper

| Want | Read |
| ---- | ---- |
| Every piece, port and config root | [`docs/diagrams/topology.svg`](docs/diagrams/topology.svg) |
| The path one prompt travels, step by step | [`docs/diagrams/prompt-path.svg`](docs/diagrams/prompt-path.svg) |
| Connect, pair, attach — the way in | [`docs/images/web-handshake.svg`](docs/images/web-handshake.svg) |
| The long-form install | [`INSTALL.md`](INSTALL.md) |
| Each setup step, and fixing one by hand | [`docs/from-clone.md`](docs/from-clone.md) |
| Wiring: ports, config, state, service units | [`docs/web-client-anatomy.md`](docs/web-client-anatomy.md) |
| Buttons, pairing detail, fixtures, conformance | [`web-client/USAGE.md`](web-client/USAGE.md) |
| Maintainer's detail, verified behaviours | [`web-client/README.md`](web-client/README.md) |
| The wire protocol | [`docs/rpc-envelope.md`](docs/rpc-envelope.md) |
| Why the design is shaped this way | [`DESIGN.md`](DESIGN.md) |
| Config keys and environment variables | [`docs/env-vars.md`](docs/env-vars.md) |
| Trust model and privacy | [`docs/privacy.md`](docs/privacy.md) |