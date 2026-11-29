/**
 * Image handles on the client side (design: image references).
 *
 * The machine sends `{type:"image_ref", ref, mime, bytes}` instead of an
 * image's base64 when the client asks. Two things must hold, and the second is
 * the one that would hurt:
 *
 *  1. the handle must fold onto the row as a fetchable handle, and
 *  2. it must NOT change the row's identity. Rows are keyed
 *     `hash(role|timestamp|contentSignature)`, so a handle that signs
 *     differently from the inline block it replaces gives the SAME message a
 *     different id on replay — the live row and the replayed row stop matching,
 *     and one of them disappears. That is a silent, permanent data-loss bug,
 *     not a rendering one.
 */
import { describe, expect, it } from "vitest"
import {
  contentSignature,
  identify,
  imageRefsFromContent,
} from "../src/content-identity.js"
import { TranscriptReducer } from "../src/reducer.js"

const INLINE = { type: "image", mimeType: "image/jpeg", data: "QUJDRA==" }
const HANDLE = {
  type: "image_ref",
  ref: "9f2c1e7a4b0d3c6f1a5e",
  mime: "image/jpeg",
  bytes: 4,
}

describe("contentSignature", () => {
  it("signs a handle exactly like the inline block it replaces", () => {
    // The whole reason this test exists.
    expect(contentSignature([HANDLE])).toBe(contentSignature([INLINE]))
  })

  it("keeps that true alongside other blocks", () => {
    const text = { type: "text", text: "Read image file [image/jpeg]" }
    expect(contentSignature([text, HANDLE])).toBe(
      contentSignature([text, INLINE]),
    )
  })

  it("still separates different mime types", () => {
    expect(contentSignature([HANDLE])).not.toBe(
      contentSignature([{ ...HANDLE, mime: "image/png" }]),
    )
  })
})

describe("identify", () => {
  it("gives the live message and its handle-carrying replay the same row id", () => {
    const live = { role: "toolResult", timestamp: 10, content: [INLINE] }
    const replay = { role: "toolResult", timestamp: 10, content: [HANDLE] }
    expect(identify(live)).toBe(identify(replay))
  })
})

describe("imageRefsFromContent", () => {
  it("reads the handles and ignores everything else", () => {
    expect(
      imageRefsFromContent([{ type: "text", text: "hi" }, HANDLE, INLINE]),
    ).toEqual([{ ref: HANDLE.ref, mime: "image/jpeg", bytes: 4 }])
  })

  it("drops a handle with no ref", () => {
    expect(
      imageRefsFromContent([{ type: "image_ref", mime: "image/png" }]),
    ).toEqual([])
  })
})

describe("reducer", () => {
  it("folds a replayed handle into the row without a payload", () => {
    const reducer = new TranscriptReducer()
    reducer.applyEntries(
      [
        {
          id: "e1",
          parentId: null,
          type: "message",
          message: {
            role: "assistant",
            timestamp: 10,
            content: [{ type: "text", text: "screenshot" }, HANDLE],
          },
        },
      ],
      "e1",
    )
    const item = reducer.snapshot().items[0]!
    expect(item.images).toBe(1)
    expect(item.imageRefs).toEqual([
      { ref: HANDLE.ref, mime: "image/jpeg", bytes: 4 },
    ])
    // The point of the whole design: no bytes arrived, so none are held.
    expect(item.imageParts).toBeUndefined()
  })

  it("settles a tool card from a handle-carrying toolResult", () => {
    const reducer = new TranscriptReducer()
    reducer.apply({
      rpc: {
        type: "tool_execution_start",
        toolCallId: "c1",
        toolName: "read",
        args: { path: "/tmp/p1.jpg" },
      },
    })
    reducer.applyEntries(
      [
        {
          id: "e1",
          parentId: null,
          type: "message",
          message: {
            role: "toolResult",
            toolCallId: "c1",
            content: [
              { type: "text", text: "Read image file [image/jpeg]" },
              HANDLE,
            ],
          },
        },
      ],
      "e1",
    )
    const card = reducer.snapshot().items.find((i) => i.kind === "tool")!
    expect(card.images).toBe(1)
    expect(card.imageRefs).toHaveLength(1)
    expect(card.imageParts).toBeUndefined()
  })

  it("keeps ONE row when the live frame was inline and the replay is a handle", () => {
    // The regression this guards is a row vanishing after a reload.
    const reducer = new TranscriptReducer()
    reducer.apply({
      rpc: {
        type: "message_start",
        message: { role: "assistant", timestamp: 10, content: [INLINE] },
      },
    })
    reducer.apply({
      rpc: {
        type: "message_end",
        message: { role: "assistant", timestamp: 10, content: [INLINE] },
      },
    })
    const liveRow = reducer.snapshot().items[0]!.row
    expect(liveRow).toBe("assistant#1") // provisional, before any entry id
    reducer.applyEntries(
      [
        {
          id: "e1",
          parentId: null,
          type: "message",
          message: { role: "assistant", timestamp: 10, content: [HANDLE] },
        },
      ],
      "e1",
    )
    const items = reducer.snapshot().items
    // ONE row, not two. The key moves from the provisional `assistant#1` to the
    // entry id — that re-key is how every live row settles on replay — but the
    // handle must NOT birth a second row or swallow this one.
    expect(items).toHaveLength(1)
    expect(items[0]!.row).toBe("e1")
    // The bytes the live frame already delivered are kept: the reader watched
    // this picture arrive, so clicking it must not cost a round trip. A row
    // that traded its bytes for a handle on reload would re-fetch what it
    // already had.
    expect(items[0]!.imageParts).toHaveLength(1)
    expect(items[0]!.imageRefs).toBeUndefined()
    expect(items[0]!.images).toBe(1)
  })

  it("births a row for an entry whose ONLY content is a handle", () => {
    // The trap in the fold: an assistant entry with no prose and no image
    // births nothing (its thinking is not a row, its tool calls are cards).
    // Counting only inline image blocks makes a handle look like "no image",
    // and the picture disappears after a reload with no error anywhere.
    const reducer = new TranscriptReducer()
    reducer.applyEntries(
      [
        {
          id: "e1",
          parentId: null,
          type: "message",
          message: {
            role: "assistant",
            timestamp: 10,
            content: [HANDLE],
          },
        },
      ],
      "e1",
    )
    const items = reducer.snapshot().items
    expect(items).toHaveLength(1)
    expect(items[0]!.images).toBe(1)
    expect(items[0]!.imageRefs).toHaveLength(1)
  })
})
