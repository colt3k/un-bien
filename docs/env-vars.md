# un-bien environment variables

All knobs, one page. Status marks: **live** = honored by the running code,
**landing** = part of an in-flight change (design noted).

## State & location

### `UNBIEN_STATE_DIR` _(landing — design 01M1CB6Q)_

The state root for everything that is **not config**: the extension's logs
(`envelope-debug.log`, `panel-bridge.log`), locks, sessions dir, deployed
skills, `peers.json` (pairing trust — survives migration deliberately), and
the relay's `mesh.db` + `relay.log` (the relay honors this same root).

Resolution order (first match wins):

```
UNBIEN_STATE_DIR > UNBIEN_DIR > UNBIEN_HOME > ${XDG_STATE_HOME:-~/.local/state}/un-bien
```

Config is intentionally NOT here — it stays at
`<PI_CODING_AGENT_DIR>/extensions/un-bien.json` (see `PI_CODING_AGENT_DIR`
below). A one-time migration moves old `~/.pi/un-bien` contents into the
resolved root (move-old-if-new-absent; never throws; `peers.json` carried).

### `UNBIEN_DIR` _(live, legacy)_

Absolute override of the state dir itself (pre-`UNBIEN_STATE_DIR` knob, kept
for the test suites). Lower precedence than `UNBIEN_STATE_DIR`.

### `UNBIEN_HOME` _(live, legacy)_

Stand-in `$HOME`; state lives at `<UNBIEN_HOME>/.pi/un-bien`. Long-standing
test/override knob; lowest precedence of the three.

## Relay

### `UNBIEN_MESH_DB_PATH` _(live)_

Direct override for the relay's room-state database path — wins over
everything, including the state-root derivation. Before the state-dir change
the default was **CWD-relative** `data/mesh.db` (the relay's DB location was
an accident of its launch directory — three stray `mesh.db` files existed on
disk because of it); the new default derives from the state root.

### `UNBIEN_RELAY_PORT` _(live)_

Relay listen port. Default: `3000`.

### `RELAY_MAX_CT_MIB` _(live)_

Outer-envelope ciphertext cap, in MiB, enforced by the relay on WS frames.
Default: `4`. Raise only with reason — it is the transport's frame ceiling
(see also the get_entries paging budget, which keeps replies well under it).

### `UNBIEN_RELAY` _(live)_

Relay URL override for the extension (highest precedence over the config
file's `relay` field; used for dev and network moves — e.g. pointing at a
tailscale address).

## Extension mode flags

### `UNBIEN_DAEMON` _(live)_

`1` = headless init: the extension always auto-inits (used by detached
processes like the launcher; interactive sessions gate auto-init on a local
config already existing).

### `UNBIEN_DIRECT_CONFIG` _(live)_

Inline per-cwd config — the env var's value IS the JSON (used instead of a
`<cwd>/.pi/un-bien/config.json` file; useful for detached/headless processes).

## Text-file attachments

The phone's 📎 attaches images and text files. Two questions are answered by
two different numbers, and keeping them apart is the whole design:

1. **May this file be sent at all?** Bytes and the relay envelope.
2. **Does its text go into the context, or a path to it?** Tokens.

A 3 MB log is a fine thing to hand over and a terrible thing to paste, so the
send ceilings are generous and the inline ceiling is short. The **client**
refuses what cannot be sent; the **machine** decides presentation and re-checks
its own numbers, because a client's limit is a courtesy and this one is the last
check before bytes enter someone's context window. Code:
`web-client/src/file-attach.ts` (browser) and
`extension/src/session/received_files.ts` (machine).

This deliberately mirrors how pi handles its own large output — `read` stops at
50 KB / 2000 lines, `bash` keeps a `full_output_path`, codemode spills to a temp
file and returns the path — so a big attachment arrives as a shape the agent
already knows how to page through. A phone cannot page (it picks the bytes once,
with no chance to ask for more), which is why the equivalent move is to send a
path.

### `UNBIEN_TEXT_ATTACH_MODE` _(live)_

How an attached file is presented to the model:

- `auto` (**default**) — paste the text if the file fits both inline ceilings,
  otherwise save it and reference it. This is the default because it is the only
  mode that gets both cases right without the sender knowing which case they are
  in.
- `inline` — always paste. Over the ceiling means **trimmed**, with a notice in
  the message: never silently cut.
- `reference` — always save under the private cache dir (`0600`, named from the
  message id, never from the filename) and put the path in the message. The
  shape to force if you never want file bytes pasted into a context.

Any other value means `auto`.

### `UNBIEN_TEXT_ATTACH_MAX_KIB` _(live)_

Per-file inline ceiling, KiB. Default `96` ≈ 24,000 tokens, matching the web
client's default so both ends agree out of the box. In `auto`/`reference` this
chooses paste-vs-path; in `inline` it is where trimming starts.

### `UNBIEN_TEXT_ATTACH_MAX_TOTAL_KIB` _(live)_

Per-message inline ceiling across all attachments. Default `384` ≈ 48,000
tokens, i.e. roughly one `compaction.reserveTokens` — one message may cost the
reserve, never more. A file that no longer fits is **saved and referenced**, not
dropped.

### `UNBIEN_TEXT_ATTACH_MAX_SAVED_KIB` _(live)_

Ceiling on what will be written to disk, KiB. Default `4096`. Above it a file is
neither pasted nor saved, and the message says so in as many words.

### `UNBIEN_TEXT_ATTACH_PREVIEW_LINES` _(live)_

Lines of a saved file pasted into the message before the pointer. Default `20`
(≈500 tokens, byte-capped at 4 KiB so a file of 200-character one-liners cannot
turn a preview back into the big paste that was avoided).

This is the difference between a reference the agent opens and one it answers
around. "There is a file called `build.log`" requires no action, and small local
models routinely decline to take it; twenty lines make the file unignorable and
tell the model how much more there is to read. Set `0` for no preview.

Invalid values of the numeric knobs fall back to the default rather than
throwing: a typo in a launchd `Environment` dict must not stop a paired phone
from sending messages.

### The client's side

`?maxsendkib=`, `?maxsendtotalkib=`, `?maxinlinekib=`, `?maxfiles=` — query
string beats the stored `localStorage` setting beats the defaults. The inline
knob is clamped to 256 KiB (~64,000 tokens) however it is set, because that
number is spent from the context window; the send knobs are clamped below the
relay's envelope (`RELAY_MAX_CT_MIB`) so a permissive setting fails here rather
than in transit.

### Later, if it is needed: a real upload path

Today a file's bytes travel **inside the message** (base64 in `user_message.files`)
and `reference` mode decides only what the model _sees_. That is enough for
files up to the send ceiling, and it is the cheapest thing that works.

A genuine upload — bytes to a separate endpoint, message carries a handle — is
worth building only when one of these is true:

- **Files must exceed the relay envelope.** A 16 MiB `RELAY_MAX_CT_MIB` envelope
  is a hard ceiling on one message; a `?upload` path is not bounded by it.
- **Retries are expensive.** A rejected message re-ships the whole payload.
- **Devices need to fetch the file later**, or the file must outlive the temp
  dir.

What it would take, and the two bits that are not incidental:

1. An `upload_file` rpc (or an HTTP POST on the existing authenticated channel)
   returning a handle; `user_message.files[]` carries the handle instead of
   `text`.
2. **Content-addressed handles, not paths.** This is the pattern `image_refs`
   already uses and why: `ref` is a sha256 of the bytes, so the handle still
   names the same content after a restart, two copies collapse to one, and there
   is no filesystem to keep in sync. A `/tmp` path rots overnight, and pi's
   `read` re-encodes what it reads, so a path is not even the bytes the agent
   saw. The entry log is the durable anchor — for text files it already holds
   the bytes.
3. **A lifetime policy.** Today the temp dir has no sweeper, which is harmless
   while nothing durable points at it. The moment a handle outlives a message,
   that becomes a leak and a question (per session? per day? LRU to N MiB?).
   Decide it with the feature, not after.
4. Auth on that channel — pairing-scoped, same trust as `get_image`, and nothing
   that lets one paired device read another's files.

## Adopted from pi## Adopted from pi

### `PI_CODING_AGENT_DIR` _(pi's own)_

Determines the config tree; un-bien's config lives at
`<PI_CODING_AGENT_DIR>/extensions/un-bien.json`. Un-bien does not move config
into the state root by design.

## Dev / test only — do not export in production shells

- `UNBIEN_IDENTITY_SEED` — deterministic identity in tests.
- `UNBIEN_MCP_CWD`, `UNBIEN_MCP_NAME` — mesh MCP server context injection.
- `UNBIEN_RECEIVED_IMAGE_TYPE` — received-image type tag plumbing.
- `RELAY_ID_RE`, `RELAY_RECONNECT_BACKOFFS_MS` — relay test fixtures.
- `UNBIEN_ALLOW_FILE_IDENTITY` — ❌ **REMOVED from un-bien** (see
  `docs/identity.md`): the fail-loud identity-resolver redesign deleted it;
  nothing reads it. Its old silent fallback to a file identity caused the
  2026-08-29 phantom-identity incident (transient Keychain lock → new machine
  identity minted → stale pairing + connection flaps). The headless use case
  it served is now config: `"identity": { "storage": "file" }` in
  `un-bien.json`. If you find it exported anywhere, delete it.

## Related designs

- `01M1CB6Q` — config/state split (`UNBIEN_STATE_DIR`, relay state root).
- `01M1CAW0` — announce-after-sid (the phantom-parent fix; unrelated to env
  vars but contemporaneous).
