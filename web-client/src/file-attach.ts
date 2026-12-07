/**
 * The decisions behind attaching a TEXT file to a chat message from a phone.
 *
 * Same split as `image-attach.ts`: every question worth testing — is this a
 * text-shaped file, how big may it be, what does each failure read like, where
 * do the limits come from — is answered here, with no `File` and no DOM.
 * `file-send.ts` is the thin layer that touches bytes.
 *
 * WHY TEXT RATHER THAN EVERY FILE TYPE
 * Text is the one non-image thing the far end can actually use: pi's `read`
 * works on text, and the model's content blocks include `text`, so a text file
 * needs no new capability anywhere in the chain. A PDF or an .xlsx has no
 * receptacle at the end of this path, and shipping bytes that nothing can open
 * is how you get a confident-looking "see attached" that the agent answers with
 * "I don't see a file".
 *
 * WHY THE BUDGET IS THE FEATURE
 * An oversized attachment does not fail the upload; it quietly eats the
 * conversation. The base64 of an image is replayed to every device forever; the
 * TEXT of a file goes further — straight into pi's context, where a 400 KB log
 * tail displaces the session the user was actually having and can tip it into
 * compaction. So the limit is not a transport concern, it is the difference
 * between "attached a log" and "lost my session", and it is deliberately
 * configurable per device rather than fixed in the bundle (see `limitsFromSearch`).
 */

/** One inline text attachment, as the wire wants it.
 *
 *  The client sends NAME, SIZE and TEXT and nothing else. How those bytes are
 *  presented to the model — pasted, or saved with a path handed over instead —
 *  is the machine's decision (`session/received_files.ts`), because it owns the
 *  context window they are going into. `storage`/`path` exist here so the same
 *  shape can describe what the machine decided on the way back. */
export type WireFile = {
  name: string
  mime?: string
  /** Bytes of the SOURCE file, before any cut. Rendered, and the machine's
   *  limit is checked against it — not against what survived the cut. */
  bytes: number
  text?: string
  storage?: "inline" | "file"
  truncated?: boolean
  /** Machine-assigned: where it saved the bytes, when storage is "file". */
  path?: string
}

/** Per-device budgets. FOUR numbers because there are two different questions,
 *  and conflating them is what made a 96 KiB cap feel arbitrary next to a
 *  1.1 MB image:
 *
 *   1. May this file be SENT at all?   → `maxSendKiB`, `maxSendTotalKiB`,
 *      `maxFiles`. A transport question, answered by bytes and the relay's
 *      envelope.
 *   2. Should its TEXT go into the context, or a path to it? → `maxInlineKiB`.
 *      A context question, answered by tokens.
 *
 *  `maxInlineKiB` is ADVISORY on this side of the wire: the machine owns the
 *  presentation decision (`UNBIEN_TEXT_ATTACH_MODE`) and re-checks its own
 *  `UNBIEN_TEXT_ATTACH_MAX_KIB`. It exists so the composer's chip can tell the
 *  truth — "this will be saved, not pasted" — before anything is sent, and so
 *  that the two ends agree out of the box.
 */
export type TextLimits = {
  /** At or under this, pasting the text is worth it: the agent is being asked
   *  about THIS file right now, and paying a `read` round trip to see something
   *  already in hand is worse. Above it, a path is cheaper and the agent can
   *  page through it the way it pages through any file. */
  maxInlineKiB: number
  /** Per-file ceiling on sending anything. Deliberately far above the inline
   *  budget: a 2 MB log is a fine thing to hand over and a terrible thing to
   *  paste. */
  maxSendKiB: number
  /** Per-message ceiling on sending anything. */
  maxSendTotalKiB: number
  maxFiles: number
}

export const DEFAULT_TEXT_LIMITS: TextLimits = {
  maxInlineKiB: 96,
  maxSendKiB: 4096,
  maxSendTotalKiB: 8192,
  maxFiles: 4,
}

/** Ceilings on the knobs themselves. Two purposes, and only one of them is the
 *  relay: the transport cap exists because a 16 MiB envelope (`RELAY_MAX_CT_MIB`)
 *  kills a too-large message somewhere with a worse error than we can give here.
 *  The inline cap exists because inline text is TOKENS — 256 KiB is already
 *  ~64,000 tokens, roughly a quarter of a 262k window in one attachment — so
 *  that knob is clamped hard on purpose while the send knobs are not. */
export const LIMIT_CEILINGS = {
  maxInlineKiB: 256,
  maxSendKiB: 8192,
  maxSendTotalKiB: 12288,
  maxFiles: 8,
}

const KIB = 1024

/** Parse one knob: a positive integer in KiB (or a count), else the fallback.
 *  Garbage falls back rather than throwing — a typo in a URL must not take the
 *  composer down. */
function knob(raw: string | null, fallback: number, ceiling: number): number {
  if (raw === null) return fallback
  const n = Number.parseInt(raw, 10)
  if (!Number.isFinite(n) || n < 1) return fallback
  return Math.min(n, ceiling)
}

/** Per-device overrides from the query string:
 *
 *      ?maxsendkib=8192&maxsendtotalkib=12288&maxinlinekib=32&maxfiles=6
 *
 *  A query hatch rather than a settings screen because there is no settings
 *  screen to put it in yet, and because the value travels with a shared link —
 *  "here's my build of the client, take bigger files for this one" is the actual
 *  use. Absent everything returns the defaults. */
export function limitsFromSearch(
  search: string,
  fallback: TextLimits = DEFAULT_TEXT_LIMITS,
): TextLimits {
  const params = new URLSearchParams(
    search.startsWith("?") ? search.slice(1) : search,
  )
  return {
    maxInlineKiB: knob(
      params.get("maxinlinekib"),
      fallback.maxInlineKiB,
      LIMIT_CEILINGS.maxInlineKiB,
    ),
    maxSendKiB: knob(
      params.get("maxsendkib"),
      fallback.maxSendKiB,
      LIMIT_CEILINGS.maxSendKiB,
    ),
    maxSendTotalKiB: knob(
      params.get("maxsendtotalkib"),
      fallback.maxSendTotalKiB,
      LIMIT_CEILINGS.maxSendTotalKiB,
    ),
    maxFiles: knob(
      params.get("maxfiles"),
      fallback.maxFiles,
      LIMIT_CEILINGS.maxFiles,
    ),
  }
}

/** The same knobs, persisted. Takes a Storage-LIKE object so the test can hand
 *  in a Map and this file never touches `window.localStorage`. Malformed JSON
 *  and out-of-range values fall back per-knob, never whole. */
export function limitsFromStorage(
  storage: { getItem(key: string): string | null } | null | undefined,
  fallback: TextLimits = DEFAULT_TEXT_LIMITS,
): TextLimits {
  if (!storage) return fallback
  let parsed: unknown
  try {
    parsed = JSON.parse(storage.getItem(LIMITS_STORAGE_KEY) ?? "")
  } catch {
    return fallback
  }
  if (typeof parsed !== "object" || parsed === null) return fallback
  const raw = parsed as Record<string, unknown>
  const pick = (key: keyof TextLimits, ceiling: number): number => {
    const v = raw[key]
    if (typeof v !== "number" || !Number.isFinite(v) || v < 1)
      return fallback[key]
    return Math.min(Math.floor(v), ceiling)
  }
  return {
    maxInlineKiB: pick("maxInlineKiB", LIMIT_CEILINGS.maxInlineKiB),
    maxSendKiB: pick("maxSendKiB", LIMIT_CEILINGS.maxSendKiB),
    maxSendTotalKiB: pick("maxSendTotalKiB", LIMIT_CEILINGS.maxSendTotalKiB),
    maxFiles: pick("maxFiles", LIMIT_CEILINGS.maxFiles),
  }
}

export const LIMITS_STORAGE_KEY = "unbien.textAttachLimits"

/** Precedence: query string > stored setting > defaults. The query string wins
 *  because it is the deliberate, per-load choice; a stored setting is what
 *  someone set for their own device and should not outrank a URL they just
 *  chose to open. */
export function resolveLimits(
  search: string,
  storage?: { getItem(key: string): string | null } | null,
): TextLimits {
  return limitsFromSearch(search, limitsFromStorage(storage))
}

export function limitsToStorage(
  storage: { setItem(key: string, value: string): void } | null | undefined,
  limits: TextLimits,
): void {
  try {
    storage?.setItem(LIMITS_STORAGE_KEY, JSON.stringify(limits))
  } catch {
    /* private mode / quota: the defaults are a fine answer */
  }
}

/** Extensions the far end can use as text. Deliberately a list rather than
 *  "anything that is not an image": the promise being kept is "the agent can
 *  read this", and the cheapest way to keep it is to only take names whose
 *  contents are text. */
export const TEXT_EXTENSIONS: readonly string[] = [
  "txt",
  "md",
  "markdown",
  "mdx",
  "rst",
  "log",
  "csv",
  "tsv",
  "json",
  "jsonc",
  "json5",
  "ndjson",
  "jsonl",
  "yaml",
  "yml",
  "toml",
  "ini",
  "cfg",
  "conf",
  "env",
  "properties",
  "xml",
  "html",
  "htm",
  "css",
  "scss",
  "sass",
  "less",
  "svg",
  "js",
  "mjs",
  "cjs",
  "jsx",
  "ts",
  "tsx",
  "vue",
  "svelte",
  "py",
  "rb",
  "go",
  "rs",
  "java",
  "kt",
  "kts",
  "swift",
  "c",
  "h",
  "cc",
  "cpp",
  "hpp",
  "cs",
  "php",
  "pl",
  "lua",
  "r",
  "sql",
  "sh",
  "bash",
  "zsh",
  "fish",
  "ps1",
  "bat",
  "diff",
  "patch",
  "po",
  "pot",
  "tex",
  "gradle",
  "tf",
  "proto",
  "graphql",
]

/** Files with no extension that are still text. */
export const TEXT_BASENAMES: readonly string[] = [
  "dockerfile",
  "makefile",
  "rakefile",
  "gemfile",
  "justfile",
  "procfile",
  "vagrantfile",
  "cmakelists.txt",
  "license",
  "readme",
  "changelog",
  "notes",
  "todo",
  "authors",
  "contributors",
  ".gitignore",
  ".gitattributes",
  ".env",
  ".npmrc",
  ".nvmrc",
  ".editorconfig",
  ".eslintrc",
  ".prettierrc",
]

/** `text/*` plus the structured types browsers report for text-shaped files.
 *  An unknown `text/anything` is accepted on purpose — the sniff below is the
 *  real check, and a mislabelled binary cannot pass it. */
export function isTextMime(mime: string | undefined): boolean {
  if (typeof mime !== "string" || mime === "") return false
  const base = mime.split(";")[0]?.trim().toLowerCase() ?? ""
  if (base.startsWith("text/")) return true
  return (
    base === "application/json" ||
    base.endsWith("+json") ||
    base === "application/xml" ||
    base.endsWith("+xml") ||
    base === "application/x-yaml" ||
    base === "application/yaml" ||
    base === "application/toml" ||
    base === "application/x-sh" ||
    base === "application/sql" ||
    base === "application/csv" ||
    base === "application/x-httpd-php"
  )
}

/** Is the NAME one we expect to contain text? Needed because Android's picker
 *  hands `application/octet-stream` (or nothing) for a great many text files —
 *  the type is frequently useless, so the name carries the load and the byte
 *  sniff decides. */
export function isTextName(name: string | undefined): boolean {
  if (typeof name !== "string" || name === "") return false
  const base = name.trim().toLowerCase()
  if (TEXT_BASENAMES.includes(base)) return true
  const dot = base.lastIndexOf(".")
  if (dot < 0) return false
  return TEXT_EXTENSIONS.includes(base.slice(dot + 1))
}

/** Does the picker's file look like text we can attach? Type OR name is enough
 *  (see above); the sniff in `readTextFile` is what actually decides, since a
 *  `.txt` renamed from a PDF is still a PDF. */
export function isAttachableTextFile(file: {
  name?: string
  type?: string
}): boolean {
  return isTextMime(file.type) || isTextName(file.name)
}

/** Refuse an attachment whose leading bytes are not text.
 *
 *  Two tests, because they catch different things: a NUL byte is the classic
 *  binary marker (and kills most truncation logic), while a control-character
 *  rate above 1% catches UTF-16 payloads, RTF and compressed data that happen to
 *  start with printable bytes. Tabs/CR/LF/form feed are exempt — real text is
 *  full of them.
 *
 *  A byte-order mark is NOT binary: U+FEFF arrives as EF BB BF in UTF-8 (and as
 *  FF FE / FE FF in UTF-16, which the control-rate test would otherwise reject).
 *  `decodeTextHead` reports it so the caller can strip it. */
export function looksBinary(head: Uint8Array): boolean {
  const sample = head.subarray(0, 8192)
  if (sample.length === 0) return false
  // UTF-16 BOMs are unambiguous, and the control-rate test below would call
  // them binary (FF FE is 50% control bytes on its own).
  if (
    (sample[0] === 0xff && sample[1] === 0xfe) ||
    (sample[0] === 0xfe && sample[1] === 0xff)
  )
    return false
  let control = 0
  for (let i = 0; i < sample.length; i += 1) {
    const b = sample[i] as number
    if (b === 0) return true
    if (b === 9 || b === 10 || b === 13 || b === 12) continue
    // Only C0 controls and DEL count. High bytes (0x80-0xFF) are NOT counted:
    // they are how UTF-8 spells é, ü and ✓, and a rate test over them rejects
    // every non-English text file this feature exists to send.
    if (b < 32 || b === 127) control += 1
  }
  if (control / sample.length > 0.01) return true
  // The check the control rate cannot make: a real text file is valid UTF-8, and
  // a PDF or a zip renamed to .txt is not. This is what catches the high-byte
  // binaries the loop above deliberately lets through.
  return !isProbablyUtf8(sample)
}

/** Is this a valid UTF-8 sequence? Tolerant of a cut at the END: `looksBinary`
 *  is handed the leading bytes of a larger file, and a head that stops halfway
 *  through a multi-byte character is a fact about the head, not about the file.
 *  So a failure is retried with up to three trailing bytes dropped before it
 *  counts. */
export function isProbablyUtf8(bytes: Uint8Array): boolean {
  for (let drop = 0; drop <= 3; drop += 1) {
    const end = bytes.length - drop
    if (end < 0) continue
    try {
      // ignoreBOM so a leading BOM is validated as the bytes it is rather than
      // quietly removed by the decoder (same reason as `decodeTextHead`).
      new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(
        bytes.subarray(0, end),
      )
      return true
    } catch {
      /* try again with one fewer trailing byte */
    }
  }
  return false
}

/** The UTF-8 byte-order mark, as a CHARACTER (U+FEFF). A literal rather than a
 *  pattern: `startsWith(/^/)` stringifies the regex and tests whether the text
 *  contains `/^/`, which is never true and would pass every BOM through. */
const BOM = "\uFEFF"

export function stripBom(text: string): { text: string; hadBom: boolean } {
  if (text.startsWith(BOM)) return { text: text.slice(1), hadBom: true }
  return { text, hadBom: false }
}

export type TextHead = {
  text: string
  /** True when bytes were dropped from the end to respect the cap. */
  truncated: boolean
  hadBom: boolean
}

/** Decode at most `capBytes` of a file as UTF-8.
 *
 *  The cut backs off to a UTF-8 boundary. Truncating at an arbitrary byte lands
 *  in the middle of a multi-byte character and yields U+FFFD as the LAST
 *  character of a log the agent is about to quote back — a mojibake artifact
 *  with nothing to do with the user's file. A continuation byte is `10xxxxxx`,
 *  so walking back over those is the whole fix.
 */
export function decodeTextHead(bytes: Uint8Array, capBytes: number): TextHead {
  const truncated = bytes.length > capBytes
  let end = truncated ? capBytes : bytes.length
  if (truncated) {
    // The byte AT `end` is the first one being dropped. While it is a UTF-8
    // continuation byte (10xxxxxx) it belongs to a character that began
    // earlier, so that character is split and `end` backs off. It stops on a
    // leading or ASCII byte: that one begins a character excluded whole.
    //
    // Without this the cut lands mid-character and the LAST thing the agent
    // reads is a U+FFFD that has nothing to do with the user's file.
    let backed = 0
    while (end > 0 && backed < 4 && ((bytes[end] as number) & 0xc0) === 0x80) {
      end -= 1
      backed += 1
    }
  }
  const decoded = new TextDecoder("utf-8", {
    fatal: false,
    // Do NOT "fix" this to the default. A utf-8 TextDecoder REMOVES a leading
    // BOM unless ignoreBOM is set, so with the default this function would hand
    // back clean text and a `hadBom` of false — a signal that is not merely
    // unused but wrong. Keeping the bytes here means one place (`stripBom`) owns
    // the decision, and the answer it reports is the truth.
    ignoreBOM: true,
  }).decode(bytes.subarray(0, end))
  const { text, hadBom } = stripBom(decoded)
  return { text, truncated, hadBom }
}

export type Room =
  | { ok: true }
  | { ok: false; reason: "count" | "file" | "total"; bytes?: number }

/** Can this file still be staged, given what is already staged?
 *
 *  THREE limits, three different failures, and each needs its own sentence: too
 *  many chips on the composer, one file too big to ship at all, and a message
 *  whose payload is too big to ship together. All three are TRANSPORT questions —
 *  the context question is separate (`willInline`), and going over the inline
 *  budget is deliberately not a refusal.
 */
export function fileRoom(
  staged: readonly { bytes: number }[],
  incoming: { bytes: number },
  limits: TextLimits = DEFAULT_TEXT_LIMITS,
): Room {
  if (staged.length >= limits.maxFiles) return { ok: false, reason: "count" }
  const maxSendBytes = limits.maxSendKiB * KIB
  if (incoming.bytes > maxSendBytes)
    return { ok: false, reason: "file", bytes: maxSendBytes }
  const used = staged.reduce((sum, f) => sum + f.bytes, 0)
  const maxSendTotalBytes = limits.maxSendTotalKiB * KIB
  if (used + incoming.bytes > maxSendTotalBytes)
    return { ok: false, reason: "total", bytes: maxSendTotalBytes }
  return { ok: true }
}

/** Will this file's TEXT land in the message, or a path to a saved copy?
 *
 *  Advisory, and the composer shows it because it is information the sender
 *  wants before they hit send: "this 3 MB log will be saved where the agent can
 *  read it" and "this 4 KB config will be pasted inline" are different messages,
 *  and finding out after the fact reads like a silent downgrade. The machine
 *  makes the real call — its inline ceiling may differ from this one, and a
 *  client is not entitled to decide what someone else's context window holds. */
export function willInline(
  bytes: number,
  limits: TextLimits = DEFAULT_TEXT_LIMITS,
): boolean {
  return bytes <= limits.maxInlineKiB * KIB
}

/** What a refusal reads like. Three reasons, three sentences, because "too
 *  big" is unactionable: the reader needs to know WHICH ceiling they hit and
 *  that a knob exists. Note that hitting the inline budget is NOT one of these
 *  reasons — going over it changes how a file is delivered, not whether it can
 *  be sent. */
export function fileRoomMessage(
  room: Exclude<Room, { ok: true }>,
  limits: TextLimits = DEFAULT_TEXT_LIMITS,
): string {
  if (room.reason === "count")
    return `only ${limits.maxFiles} files per message — remove one first`
  if (room.reason === "file")
    return `${limits.maxSendKiB} KiB is the send limit per file — send the part you need, or raise it with ?maxsendkib=${Math.min(
      limits.maxSendKiB * 2,
      LIMIT_CEILINGS.maxSendKiB,
    )} on this URL`
  return `${limits.maxSendTotalKiB} KiB per message — remove a file, or raise it with ?maxsendtotalkib=${Math.min(
    limits.maxSendTotalKiB * 2,
    LIMIT_CEILINGS.maxSendTotalKiB,
  )}`
}

/** The effective budget on this device, read from wherever a browser keeps
 *  these. Guarded twice over: the unit tests run where there is no
 *  `location`/`localStorage`, and Safari in private mode throws on touching
 *  `localStorage` rather than returning null — either way the defaults are the
 *  right answer, not a white screen. */
export function deviceLimits(): TextLimits {
  try {
    const g = globalThis as {
      location?: { search?: string }
      localStorage?: { getItem(key: string): string | null }
    }
    return resolveLimits(g.location?.search ?? "", g.localStorage)
  } catch {
    return DEFAULT_TEXT_LIMITS
  }
}

export const UnsupportedFileError = class extends Error {
  constructor(what: string) {
    super(`not a text file: ${what}`)
    this.name = "UnsupportedFileError"
  }
}

export const FileTooLargeError = class extends Error {
  constructor(readonly maxBytes: number) {
    super(`file is larger than ${Math.round(maxBytes / KIB)} KiB`)
    this.name = "FileTooLargeError"
  }
}

/** The sentence the toast shows. Naming the knob is the point: someone turned
 *  `accept` into a text picker because they had a specific file in mind, and
 *  "too big" without a number sends them guessing. */
export function fileFailureMessage(
  error: unknown,
  what: string,
  limits: TextLimits = DEFAULT_TEXT_LIMITS,
): string {
  if (error instanceof UnsupportedFileError)
    return `cannot read ${what} as text — send text files, or paste the part you need`
  if (error instanceof FileTooLargeError)
    return `${what} is over the ${limits.maxSendKiB} KiB send limit — send the part you need, or raise it with ?maxsendkib=${Math.min(
      limits.maxSendKiB * 2,
      LIMIT_CEILINGS.maxSendKiB,
    )} on this URL`
  const detail = error instanceof Error ? error.message : String(error)
  return `cannot read ${what}: ${detail}`
}

/** One line under a chip: name, size, and what will happen to it.
 *
 *  `saved` is the one worth spending pixels on. Without it, a 3 MB log and a
 *  3 KB config look like the same kind of attachment, and the difference — one
 *  arrives as text, the other as a path the agent reads — is the thing the
 *  sender would want to know before they hit send. */
export function fileCaption(f: {
  name: string
  bytes: number
  saved?: boolean
}): string {
  const size = `${Math.max(1, Math.round(f.bytes / KIB))} KB`
  return f.saved ? `${f.name} · ${size} (saved)` : `${f.name} · ${size}`
}
