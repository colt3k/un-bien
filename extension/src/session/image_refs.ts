/**
 * Image references: send a HANDLE for an image instead of its bytes.
 *
 * An image block is `{type:"image", data: base64, mimeType}`. Those bytes are
 * the single heaviest thing in a transcript, and they are paid for twice: once
 * when the tool result lands on the live plane, and again on EVERY later
 * `get_entries` replay, to EVERY device, for the life of the session. A 200 KB
 * photo is ~163k characters of base64 in every future page.
 *
 * So a client that asks (`get_entries {imageRefs: true}`) gets a handle
 * instead: `{type:"image_ref", ref, mime, bytes}`. The client draws a link, and
 * fetches the bytes only when the reader clicks (`get_image {ref}`).
 *
 * Why a content hash and not a path: the bytes already live in pi's session
 * log, which is immutable and survives an extension restart. A filesystem path
 * would rot (the file in /tmp is gone tomorrow), and pi's `read` re-encodes
 * what it reads, so the path is not even the image the agent saw. The hash
 * names the bytes themselves — same image, same ref, no storage to keep in
 * sync, and two copies of one picture collapse to one handle.
 *
 * The live plane is NOT stripped: the machine broadcasts one envelope to the
 * whole room, and the native app still expects inline bytes there. A fresh
 * image therefore still arrives once, inline; it becomes a handle on the next
 * replay. The web client renders both shapes as the same link, so the reader
 * cannot tell which plane a row came from.
 */

import { createHash } from "node:crypto"
import type { PortEntry } from "../core/port.js"

/** Block type a stripped image becomes. Mirrors `image` in every way the
 *  transcript cares about — see `contentSignature` on the client, which must
 *  produce the SAME identity token for both shapes. */
export const IMAGE_REF_TYPE = "image_ref"

export interface ImageRefBlock {
  type: typeof IMAGE_REF_TYPE
  /** Content-addressed id: hex sha256 of the base64 payload, first 20 chars. */
  ref: string
  mime: string
  /** Decoded byte count, so the link can say what it would cost to open. */
  bytes: number
}

/** The ref for one base64 payload. Fixed length, URL-safe, collision-free for
 *  any plausible session (20 hex chars = 80 bits). */
export function imageRefFor(data: string): string {
  return createHash("sha256").update(data, "utf8").digest("hex").slice(0, 20)
}

/** Decoded size of a standard-base64 string, without decoding it. */
export function decodedBytes(base64: string): number {
  const padding = base64.endsWith("==") ? 2 : base64.endsWith("=") ? 1 : 0
  return Math.max(0, Math.floor((base64.length * 3) / 4) - padding)
}

function isImageBlock(block: Record<string, unknown>): boolean {
  return (
    block["type"] === "image" &&
    typeof block["data"] === "string" &&
    typeof block["mimeType"] === "string" &&
    (block["data"] as string).length > 0
  )
}

/** Replace every image block in one entry's content with a handle. Returns the
 *  entry UNCHANGED (same object) when it carries no images, which is the
 *  overwhelmingly common case — paging measures the fitted size afterwards, so
 *  a copy would be pure cost.
 *
 *  Only `message.content` arrays are touched. A bare string content has no
 *  blocks to replace. */
export function stripImageBlocks(entry: PortEntry): PortEntry {
  const message = (entry as { message?: unknown }).message as
    Record<string, unknown> | undefined
  const content = message?.content
  if (!Array.isArray(content)) return entry

  let stripped = false
  const next = content.map((raw) => {
    const block = raw as Record<string, unknown>
    if (!block || typeof block !== "object" || !isImageBlock(block)) return raw
    stripped = true
    const data = block["data"] as string
    const ref: ImageRefBlock = {
      type: IMAGE_REF_TYPE,
      ref: imageRefFor(data),
      mime: block["mimeType"] as string,
      bytes: decodedBytes(data),
    }
    return ref as unknown as typeof raw
  })
  if (!stripped) return entry
  return {
    ...entry,
    message: { ...message, content: next },
  } as PortEntry
}

/** Resolve a handle back to its bytes by scanning the entry log.
 *
 *  O(session) and O(1) memory, run once per click. Hashing the payloads of a
 *  500 KB session costs milliseconds; keeping a ref→bytes map beside the log
 *  would be a second copy of the transcript's heaviest field, and it would go
 *  stale on restart. The log is the source of truth — read it. */
export function resolveImageRef(
  entries: PortEntry[],
  ref: string,
): { data: string; mime: string } | undefined {
  for (const entry of entries) {
    const content = (entry as { message?: { content?: unknown } }).message
      ?.content
    if (!Array.isArray(content)) continue
    for (const raw of content) {
      const block = raw as Record<string, unknown>
      if (!block || typeof block !== "object" || !isImageBlock(block)) continue
      const data = block["data"] as string
      if (imageRefFor(data) !== ref) continue
      return { data, mime: block["mimeType"] as string }
    }
  }
  return undefined
}
