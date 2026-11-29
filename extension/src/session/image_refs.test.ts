/**
 * Image references: a transcript page carries a HANDLE for an image, not its
 * bytes, when the reader asks (`get_entries {imageRefs: true}`).
 *
 * The two things that matter here, and that everything else is in service of:
 *  1. an image's base64 must never ride a replay page again (that is the whole
 *     transport cost this exists to remove), and
 *  2. a client that does NOT ask must get the inline shape back unchanged — the
 *     native app renders that today, and a silent protocol change would show it
 *     nothing.
 *
 * Also guarded: the handle must resolve back to the exact bytes, and an image
 * big enough to trip the entry truncation ladder must survive as a handle
 * instead of arriving as a half-cut base64 string.
 */
import { describe, expect, it, vi } from "vitest"
import {
  decodedBytes,
  imageRefFor,
  resolveImageRef,
  stripImageBlocks,
} from "./image_refs.js"
import { createRpcHandlers, type RpcHandlersDeps } from "./rpc_handlers.js"
import { MAX_ENTRY_JSON_BYTES } from "./rpc_inbound.js"
import type { PlainPeerChannel } from "../transport/peer_channel.js"

/** Standard-base64 "ABC". Small on purpose: size behaviour is tested with a
 *  synthetic payload where a real multi-MB string would be slow to build. */
const DATA = "QUJD"
const REF = imageRefFor(DATA)

function messageEntry(
  id: string,
  content: unknown[],
  parentId: string | null = null,
) {
  return {
    type: "message",
    id,
    parentId,
    message: { role: "toolResult", content, isError: false },
  }
}

const imageBlock = (data = DATA, mime = "image/png") => ({
  type: "image",
  data,
  mimeType: mime,
})

describe("imageRefFor", () => {
  it("is content-addressed: same bytes, same ref", () => {
    expect(imageRefFor(DATA)).toBe(REF)
    expect(imageRefFor(DATA)).toBe(imageRefFor("QUJD"))
  })

  it("separates different bytes, and is fixed-length hex", () => {
    expect(imageRefFor("QUJE")).not.toBe(REF)
    expect(REF).toMatch(/^[0-9a-f]{20}$/)
  })
})

describe("decodedBytes", () => {
  it("accounts for base64 padding", () => {
    expect(decodedBytes("QUJD")).toBe(3) // "ABC", no padding
    expect(decodedBytes("QUI=")).toBe(2) // "AB"
    expect(decodedBytes("QQ==")).toBe(1) // "A"
    expect(decodedBytes("")).toBe(0)
  })
})

describe("stripImageBlocks", () => {
  it("replaces an image block with a handle that names mime and size", () => {
    const entry = messageEntry("e1", [
      { type: "text", text: "Read image file [image/png]" },
      imageBlock(),
    ])
    const out = stripImageBlocks(entry as never) as never as {
      message: { content: Record<string, unknown>[] }
    }
    expect(out.message.content[0]).toEqual({
      type: "text",
      text: "Read image file [image/png]",
    })
    expect(out.message.content[1]).toEqual({
      type: "image_ref",
      ref: REF,
      mime: "image/png",
      bytes: 3,
    })
  })

  it("returns the SAME object when there is nothing to strip", () => {
    // Paging measures every entry afterwards; copying the 99% that carry no
    // image would be pure cost on a large session.
    const entry = messageEntry("e1", [{ type: "text", text: "hi" }])
    expect(stripImageBlocks(entry as never)).toBe(entry)
  })

  it("leaves a string content alone", () => {
    const entry = { type: "message", id: "e1", message: { content: "plain" } }
    expect(stripImageBlocks(entry as never)).toBe(entry)
  })

  it("does not mutate the entry it was given", () => {
    // The entry log is the machine's own record — and `getImage` resolves from
    // it. A strip that wrote through would destroy the bytes it resolves.
    const block = imageBlock()
    const entry = messageEntry("e1", [block])
    stripImageBlocks(entry as never)
    expect(block).toEqual({ type: "image", data: DATA, mimeType: "image/png" })
  })
})

describe("resolveImageRef", () => {
  it("finds the bytes by ref", () => {
    const entries = [
      messageEntry("e1", [{ type: "text", text: "before" }]),
      messageEntry("e2", [imageBlock(DATA, "image/jpeg")]),
    ] as never[]
    expect(resolveImageRef(entries, imageRefFor(DATA))).toEqual({
      data: DATA,
      mime: "image/jpeg",
    })
  })

  it("misses cleanly on an unknown ref", () => {
    expect(
      resolveImageRef([messageEntry("e1", [imageBlock()]) as never], "nope"),
    ).toBeUndefined()
  })
})

function sessionHarness(entries: unknown[]) {
  const deps = {
    agent: null,
    session: {
      streaming: false,
      getEntries: () => ({
        entries,
        leafId: (entries.at(-1) as { id?: string } | undefined)?.id ?? null,
      }),
    },
    sessionControl: null,
    rootState: () => ({}),
    wakeAgent: vi.fn(),
    abortCurrentTurn: () => true,
  } as unknown as RpcHandlersDeps
  const sender = { send: vi.fn() } as unknown as PlainPeerChannel
  return createRpcHandlers(deps, sender)
}

describe("getEntries imageRefs", () => {
  const entries = [
    messageEntry("e1", [{ type: "text", text: "a turn" }]),
    messageEntry("e2", [
      { type: "text", text: "Read image file [image/png]" },
      imageBlock(),
    ]),
  ]

  it("keeps the inline shape for a client that did not ask", async () => {
    // The native app renders inline bytes today. Not asking must change nothing.
    const handlers = sessionHarness(entries)
    const result = await handlers.getEntries?.(undefined, false)
    const blocks = (
      result?.entries[1] as never as {
        message: { content: Record<string, unknown>[] }
      }
    ).message.content
    expect(blocks[1].type).toBe("image")
    expect(blocks[1].data).toBe(DATA)
  })

  it("sends a handle instead of the payload when asked", async () => {
    const handlers = sessionHarness(entries)
    const result = await handlers.getEntries?.(undefined, true)
    const blocks = (
      result?.entries[1] as never as {
        message: { content: Record<string, unknown>[] }
      }
    ).message.content
    expect(blocks[1]).toEqual({
      type: "image_ref",
      ref: REF,
      mime: "image/png",
      bytes: 3,
    })
    // The walk still crosses every entry, ids and parents intact.
    expect(result?.entries.map((e) => (e as { id: string }).id)).toEqual([
      "e1",
      "e2",
    ])
    expect(result?.leafId).toBe("e2")
  })

  it("carries an oversized image as a handle rather than truncating it", async () => {
    // The old failure: one huge base64 string went through
    // `fitEntryForTransport`, got cut mid-payload, and the reader got a broken
    // image with no marker they could act on. A handle has no payload to cut.
    const huge = "A".repeat(MAX_ENTRY_JSON_BYTES + 1024)
    const big = [messageEntry("e1", [imageBlock(huge, "image/jpeg")])]
    const handlers = sessionHarness(big)
    const result = await handlers.getEntries?.(undefined, true)
    const block = (
      result?.entries[0] as never as {
        message: { content: Record<string, unknown>[] }
      }
    ).message.content[0]
    expect(block.type).toBe("image_ref")
    expect(block.ref).toBe(imageRefFor(huge))
    expect(block.bytes).toBe(decodedBytes(huge))
    // …and it still resolves to the full payload.
    const image = await handlers.getImage?.(imageRefFor(huge))
    expect(image?.data.length).toBe(huge.length)
  })
})

describe("getImage", () => {
  it("resolves a ref to the exact bytes", async () => {
    const handlers = sessionHarness([
      messageEntry("e1", [imageBlock(DATA, "image/gif")]),
    ])
    expect(await handlers.getImage?.(REF)).toEqual({
      data: DATA,
      mime: "image/gif",
    })
  })

  it("returns undefined for a ref the log does not hold", async () => {
    const handlers = sessionHarness([messageEntry("e1", [imageBlock()])])
    expect(await handlers.getImage?.("deadbeefdeadbeefdead")).toBeUndefined()
  })
})
