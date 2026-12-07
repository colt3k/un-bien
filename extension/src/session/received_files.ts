/**
 * Received text-file attachments — the machine end of "attach a file from the phone".
 *
 * The client already refuses anything over its own budget; this module exists
 * because a client's limit is a courtesy and this one is the last check before
 * bytes enter someone's context window. A browser tab can be built by hand, and
 * an older client has whatever defaults it shipped with, so the numbers here are
 * the authority and they are re-read per message.
 *
 * TWO WAYS TO PRESENT A FILE, and the difference is what the model spends
 * attention on:
 *
 *   inline      the file's text goes into the message, framed with its name.
 *               Right when the agent is being asked about THIS file right now:
 *               paying a tool call and a `read` round trip to see something
 *               already in hand is worse.
 *   reference   the bytes are saved under the private cache dir and the message
 *               carries the path plus a short preview. The context cost is one
 *               line plus a preview rather than the file, and the agent pages
 *               through it with `read` — which is the same way it handles a big
 *               `bash` result, so it is not a new skill.
 *
 * The default is `auto`: inline when a file fits both ceilings, reference when
 * it does not. `UNBIEN_TEXT_ATTACH_MODE=inline|reference` forces one shape for
 * every file; see docs/env-vars.md.
 *
 * This mirrors how pi already solves the same problem for its own tools rather
 * than inventing a second answer: `bash` truncates to 50 KB / 2000 lines and
 * keeps the rest at `full_output_path`, codemode spills long output to a temp
 * file and returns the path. A phone cannot page through a file — it picks the
 * bytes once, in a taxi, with no chance to ask for more — so the equivalent move
 * is to send a path instead of a payload.
 *
 * NOT here: the picker, the file-type gate, the composer's chips. Those are
 * browser concerns and live in `web-client/src/file-attach.ts`. Framing — the
 * `<attached-file>` wrapper below — is owned HERE and only here: the client
 * sends plain `{name, mime, bytes, text}` and the machine decides what the model
 * actually reads. A second copy in the browser would be a second thing to keep
 * in sync, and a bundle that ships code no browser path ever calls.
 */
import { chmodSync, mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { _imageCacheRootDir, _safeFilenameToken } from "../image_codec.js"
import type { ClientMessage, WireFile } from "../protocol/types.js"

/** Same derivation `received_images.ts` uses for its local alias — one shape for
 *  "a user_message that arrived from an app", derived rather than copied, so the
 *  two halves of the attachment path cannot drift into disagreeing types. */
type ClientUserMessage = Extract<ClientMessage, { type: "user_message" }>

/** Per-file byte ceiling for text handed to the model inline. Matches the web
 *  client's default so the two ends agree out of the box; raise it on the
 *  machine and the client can still be tightened per device. */
export const DEFAULT_MAX_FILE_KIB = 96

/** Per-MESSAGE inline ceiling. Higher than one file, lower than four of them: a
 *  message is what has to share the context window with the conversation. */
export const DEFAULT_MAX_TOTAL_KIB = 384

/** Ceiling on what will be WRITTEN to disk for `reference` mode. Above this the
 *  file is neither pasted nor saved, and says so: a 200 MB dump is not something
 *  to hand a `read`-paging agent either, and it did not arrive over a 16 MiB
 *  relay envelope by accident. */
export const DEFAULT_MAX_SAVED_KIB = 4096

/** Lines of a saved file pasted into the message so the agent has something to
 *  orient on. This is the difference between a reference the model opens and one
 *  it answers around: "there is a file called build.log" is ignorable, the first
 *  twenty lines of it are not. Costs ~500 tokens; buys the tool call. */
export const DEFAULT_PREVIEW_LINES = 20

/** `auto` is the default and the interesting one: small files inline (paying no
 *  tool call for something already in hand), large ones save and reference
 *  (paying one line of context for something the agent can page through with
 *  `read`). `inline` and `reference` force one shape for every file, which is
 *  what you want when you are testing, or when you never want bytes pasted into
 *  a context no matter how small. */
export type TextAttachMode = "auto" | "inline" | "reference"

export type TextAttachPolicy = {
  maxFileBytes: number
  maxTotalBytes: number
  maxSavedBytes: number
  previewLines: number
  mode: TextAttachMode
}

/** Read a KiB-valued knob and return BYTES. The parameter is KiB and the return
 *  is bytes, which is why the fallback is multiplied too: passing a KiB default
 *  and returning it un-multiplied makes the DEFAULT path wrong (96 bytes, not 96
 *  KiB) while every explicitly-configured path looks right — the worst possible
 *  split, because the default is what actually ships. */
function kibEnv(name: string, fallbackKiB: number): number {
  const raw = process.env[name]
  if (typeof raw !== "string" || raw.trim() === "") return fallbackKiB * 1024
  const n = Number.parseInt(raw, 10)
  // Garbage falls back rather than throwing: a typo in a service environment
  // must not stop a paired phone from sending messages.
  if (!Number.isFinite(n) || n < 1) return fallbackKiB * 1024
  return n * 1024
}

/** The policy for this message. Read per message, so a test (or a restarted
 *  service) does not need to know when the module was first imported. */
export function textAttachPolicy(): TextAttachPolicy {
  const raw = process.env.UNBIEN_TEXT_ATTACH_MODE
  const mode: TextAttachMode =
    raw === "inline" || raw === "reference" ? raw : "auto"
  return {
    maxFileBytes: kibEnv("UNBIEN_TEXT_ATTACH_MAX_KIB", DEFAULT_MAX_FILE_KIB),
    maxTotalBytes: kibEnv(
      "UNBIEN_TEXT_ATTACH_MAX_TOTAL_KIB",
      DEFAULT_MAX_TOTAL_KIB,
    ),
    maxSavedBytes: kibEnv(
      "UNBIEN_TEXT_ATTACH_MAX_SAVED_KIB",
      DEFAULT_MAX_SAVED_KIB,
    ),
    previewLines: intEnv(
      "UNBIEN_TEXT_ATTACH_PREVIEW_LINES",
      DEFAULT_PREVIEW_LINES,
    ),
    mode,
  }
}

/** A plain integer knob (counts, not sizes). Same garbage-falls-back rule as
 *  `kibEnv`. */
function intEnv(name: string, fallback: number): number {
  const raw = process.env[name]
  if (typeof raw !== "string" || raw.trim() === "") return fallback
  const n = Number.parseInt(raw, 10)
  if (!Number.isFinite(n) || n < 0) return fallback
  return n
}

export function hasTextAttachments(msg: ClientUserMessage): boolean {
  return Array.isArray(msg.files) && msg.files.length > 0
}

/** Escape a filename for the wrapper's attributes.
 *
 *  `<` and `>` matter as much as the quote: a file literally named
 *  `</attached-file>` is legal on macOS and Linux, and unescaped it closes the
 *  wrapper before its own content — a framing hole you can hand someone a file
 *  across. */
export function escapeAttr(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/"/g, "&quot;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
}

/** Cut UTF-8 text at a BYTE ceiling without splitting a character, so a trimmed
 *  file does not end in a replacement glyph the user never typed.
 *
 *  The check reads the byte AT the cut — the first one being dropped — from the
 *  FULL buffer, not from a slice: a slice ending at the ceiling cannot see the
 *  byte that caused the split, and the backoff silently never runs. */
export function cutToBytes(text: string, maxBytes: number): string {
  const bytes = Buffer.from(text, "utf8")
  if (bytes.length <= maxBytes) return text
  let end = maxBytes
  let backed = 0
  while (end > 0 && backed < 4 && ((bytes[end] as number) & 0xc0) === 0x80) {
    end -= 1
    backed += 1
  }
  return new TextDecoder("utf-8", { fatal: false }).decode(
    bytes.subarray(0, end),
  )
}

/** The wrapper the model sees for an inline file. */
export function attachedFileText(f: {
  name: string
  bytes: number
  text: string
}): string {
  return `<attached-file name="${escapeAttr(f.name)}" bytes="${f.bytes}">\n${f.text}\n</attached-file>`
}

/** The wrapper for a saved file, carrying a preview.
 *
 *  Why a preview at all: a bare pointer is easy for a model to answer around —
 *  "there is a file called build.log" requires no action, and small local models
 *  routinely take that option. Twenty lines cost around 500 tokens and make the
 *  file unignorable: the agent sees what kind of thing it is, and the counts tell
 *  it how much more there is to read. That is what a person does when they hand
 *  over a log — "here's the tail, the rest is in this file".
 */
export function referencedFileText(f: {
  name: string
  bytes: number
  path: string
  preview?: string
  previewLineCount?: number
  totalLines?: number
}): string {
  const counts =
    typeof f.totalLines === "number" ? `, ~${f.totalLines} lines` : ""
  const head =
    f.preview === undefined
      ? "(not pasted into this message — read it from the saved path above)"
      : `(saved file, ${f.bytes} bytes${counts} — first ${
          f.previewLineCount ?? 0
        } lines shown; use read on the saved path above for the rest)\n${f.preview}`
  return `<attached-file name="${escapeAttr(f.name)}" bytes="${
    f.bytes
  }" saved-as="${escapeAttr(f.path)}">\n${head}\n</attached-file>`
}

/** The first `max` lines of a file, byte-capped so a file of 200-character
 *  one-liners cannot turn a "preview" back into the big paste we avoided. */
export function previewOf(
  text: string,
  max: number,
  maxBytes = 4096,
): { preview: string; lineCount: number } {
  if (max <= 0 || text === "") return { preview: "", lineCount: 0 }
  const lines = text.split("\n", max)
  const joined = lines.join("\n")
  const cut = cutToBytes(joined, maxBytes)
  return {
    preview: cut,
    // Count what actually shipped, not what was asked for: the byte cap can drop
    // the tail, and a block that claims 20 lines and shows 12 is a small lie in
    // the one place the agent is deciding whether to open the file.
    lineCount: cut === joined ? lines.length : cut.split("\n").length,
  }
}

function countLines(text: string): number {
  if (text === "") return 0
  let n = 1
  for (let i = 0; i < text.length; i += 1) if (text.charCodeAt(i) === 10) n += 1
  return n
}

function notice(text: string): string {
  return `<attached-file-notice>\n${text}\n</attached-file-notice>`
}

/** Where a referenced file lands. Under the same private root as received
 *  images — one directory with 0700 to reason about, rather than a second one
 *  with the same job and a different lifetime — but in `files/`, so a text
 *  attachment never looks like an image to anything that later lists the root. */
export function textAttachDir(): string {
  const dir = join(_imageCacheRootDir(), "files")
  try {
    mkdirSync(dir, { recursive: true, mode: 0o700 })
  } catch {
    /* best-effort: the write below reports the real failure */
  }
  try {
    chmodSync(dir, 0o700)
  } catch {
    /* best-effort permission hardening */
  }
  return dir
}

function extOf(name: string): string {
  const base = name.slice(name.lastIndexOf("/") + 1)
  const dot = base.lastIndexOf(".")
  if (dot <= 0) return "txt"
  const ext = base.slice(dot + 1).toLowerCase()
  return /^[a-z0-9]{1,8}$/.test(ext) ? ext : "txt"
}

/** Save one file's bytes for `reference` mode. Returns null when the write
 *  failed, so the caller can say so in the message instead of going quiet. */
function saveFile(msgId: string, index: number, file: WireFile): string | null {
  try {
    const name = `${_safeFilenameToken(msgId)}-file${index}.${extOf(file.name)}`
    const path = join(textAttachDir(), name)
    writeFileSync(path, file.text ?? "", { encoding: "utf8", mode: 0o600 })
    try {
      chmodSync(path, 0o600)
    } catch {
      /* best-effort permission hardening */
    }
    return path
  } catch (error) {
    console.error(
      `[un-bien] failed saving attached file id=${msgId} index=${index}: ${
        error instanceof Error ? error.message : String(error)
      }`,
    )
    return null
  }
}

/**
 * Turn a message's files into text blocks, in order, applying this machine's
 * policy.
 *
 * The per-file decision, in `auto` mode: pasted when it fits both inline
 * ceilings, otherwise saved and referenced with a preview. That is the shape of
 * how pi already handles its own large outputs — `bash` keeps a
 * `full_output_path` and shows head and tail, codemode spills long output to a
 * file and hands over the path — so a phone attachment arrives as the same kind
 * of thing the agent already knows how to page through.
 *
 * Nothing is dropped silently. A file that cannot be included still produces a
 * block saying so: an agent that believes it received four files and got three
 * will happily answer about the missing one, and the user has no way to notice.
 */
export function textAttachmentBlocks(
  msg: ClientUserMessage,
  policy: TextAttachPolicy = textAttachPolicy(),
): string[] {
  const files = Array.isArray(msg.files) ? msg.files : []
  if (files.length === 0) return []

  const blocks: string[] = []
  let used = 0
  files.forEach((file, index) => {
    if (typeof file?.name !== "string" || file.name === "") {
      blocks.push(
        notice(`attachment ${index + 1} has no filename and was not included`),
      )
      return
    }
    const text = typeof file.text === "string" ? file.text : ""
    const bytes = Number.isFinite(file.bytes)
      ? file.bytes
      : Buffer.byteLength(text, "utf8")

    // Charging BEFORE cutting means four small files cannot collectively
    // smuggle past the ceiling one at a time — the per-file cap is not a
    // per-message cap.
    const fitsInline =
      bytes <= policy.maxFileBytes && used + bytes <= policy.maxTotalBytes
    const inline =
      policy.mode === "inline"
        ? true
        : policy.mode === "reference"
          ? false
          : fitsInline

    if (inline) {
      const allowance = Math.min(
        policy.maxFileBytes,
        Math.max(0, policy.maxTotalBytes - used),
      )
      if (allowance === 0) {
        blocks.push(
          notice(
            `${file.name} was not pasted: this message has already used its inline allowance`,
          ),
        )
        return
      }
      used += allowance
      const cut = cutToBytes(text, allowance)
      const framed = attachedFileText({ name: file.name, bytes, text: cut })
      blocks.push(
        cut.length < text.length
          ? `${framed}\n${notice(
              `${file.name} is trimmed to the first ${cut.length} characters of ${bytes} bytes`,
            )}`
          : framed,
      )
      return
    }

    // Reference path.
    if (bytes > policy.maxSavedBytes) {
      blocks.push(
        notice(
          `${file.name} (${bytes} bytes) is over this machine's ${Math.round(
            policy.maxSavedBytes / 1024,
          )} KiB save limit and was not included`,
        ),
      )
      return
    }
    const path = saveFile(msg.id, index, file)
    if (path) {
      const { preview, lineCount } = previewOf(text, policy.previewLines)
      // A preview is context too. Charging it keeps the message ceiling honest:
      // four referenced files still cost something, even though none of them
      // pasted their text.
      used += Buffer.byteLength(preview, "utf8")
      blocks.push(
        referencedFileText({
          name: file.name,
          bytes,
          path,
          preview,
          previewLineCount: lineCount,
          totalLines: countLines(text),
        }),
      )
      return
    }

    // The save failed (disk full, permissions, whatever the machine log says).
    // Pasting what fits is the better failure — the file is still in the
    // conversation — but it goes in loudly, because a partial copy presented as
    // a file is how an agent ends up confidently describing a truncated log.
    const allowance = Math.min(
      policy.maxFileBytes,
      Math.max(0, policy.maxTotalBytes - used),
    )
    if (allowance === 0) {
      blocks.push(
        notice(
          `${file.name} could not be saved and there is no room to paste it — see the machine's log`,
        ),
      )
      return
    }
    used += allowance
    const cut = cutToBytes(text, allowance)
    blocks.push(
      `${attachedFileText({ name: file.name, bytes, text: cut })}\n${notice(
        `${file.name} could not be saved — pasted instead, ${
          cut.length < text.length
            ? `trimmed to the first ${cut.length} characters of ${bytes} bytes`
            : "in full"
        }`,
      )}`,
    )
  })
  return blocks
}
