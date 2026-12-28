<p align="center">
  <img src="app/icons/un-bien-macos-1024.png" alt="Un Bien" width="128" />
</p>

# Un Bien

Remote-control your [Pi coding agent](https://github.com/earendil-works/pi)
sessions from your phone: a native iOS/macOS client that pairs to your machine
over a relay you host, **attaches to running Pi sessions (or launches new ones)**,
renders their transcripts with styled edit/tool-result summaries, and lets you
approve tools and steer the agent — plus a local agent mesh so multiple Pi
sessions (and agents) can talk to each other.

> [![Download on the App Store](docs/images/app-store-badge.svg)](https://apps.apple.com/app/un-bien/id6807171218)
>
> **Status:** **Available on the App Store (iOS)** — macOS pending review.

[App Store (iOS)](https://apps.apple.com/app/un-bien/id6807171218) ·
[Docs](https://docs.georgeharker.com/un-bien) ·
[Install & setup](https://docs.georgeharker.com/un-bien/install.html)

**Cloned this repo?** Start at [`RUNBOOK.md`](RUNBOOK.md) — the one-screen lane — or at [`INSTALL.md`](INSTALL.md): one script,
`./scripts/setup-from-clone.sh`, builds and runs everything from this checkout —
the relay as a service, the launcher daemon, this checkout as the Pi extension,
and the browser client.

## Monorepo layout

| Path         | What it is                                                                                                                                                    |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `app/`       | Native SwiftUI client (iOS + macOS). Build/test with `swift build` / `swift test`.                                                                            |
| `extension/` | The Pi extension (TypeScript). Loaded by pointing `pi` at the repo root (`pi.extensions` → `./extension/dist`). Build with `pnpm -C extension build`.         |
| `web-client/` | Browser client (TypeScript + Vite, no framework): pair, watch and drive a session from a phone. Serve with `scripts/start.sh preview`.                        |
| `launcher/`  | The launcher daemon (`unbien-launcher`) — machine presence, not a Pi session: lets a paired device start a Pi session when none is running.                   |
| `unbien-cli/` | The `unbien` terminal client — attach to a remote session over the relay, rendered with pi's own TUI components.                                              |
| `relay/`     | The WebSocket relay (Rust, package `un-bien-relay`). A dumb routing pipe — TLS in transit; the operator can see routed plaintext, so self-host one you trust. |
| `HomebrewFormula/` | Homebrew packaging for the native relay. See the [Homebrew guide](docs/homebrew.md). |
| `scripts/`   | `setup-from-clone.sh` (clone to running setup), `relay-service.sh` (relay as a user service), `revoke-peer.sh` (audit paired devices), release.               |
| `docs/`      | Protocol notes, fixtures and diagrams.                                                                                                                                  |

## Attribution

Un Bien is derived from **[remote-pi](https://github.com/jacobaraujo7/remote_pi)**
by **Jacob Moura** ([@jacobaraujo7](https://github.com/jacobaraujo7)), used under
the MIT License. The `extension/` and `relay/` trees began as forks of that
project — thank you to Jacob and the remote-pi contributors for the original
design and implementation, which Un Bien builds on.

The original MIT license and copyright are preserved in
[`extension/LICENSE`](extension/LICENSE). Un Bien's own changes (the native app,
the rpc-envelope protocol, the monorepo consolidation, and the Un Bien rename)
are © 2026 George Harker, likewise under the MIT License.
