import { describe, expect, it } from "vitest"
import {
  DEFAULT_TEXT_LIMITS,
  FileTooLargeError,
  LIMIT_CEILINGS,
  UnsupportedFileError,
  decodeTextHead,
  deviceLimits,
  fileCaption,
  willInline,
  fileFailureMessage,
  fileRoom,
  fileRoomMessage,
  isAttachableTextFile,
  limitsFromSearch,
  limitsFromStorage,
  looksBinary,
  resolveLimits,
  stripBom,
} from "../src/file-attach.js"

const enc = new TextEncoder()
/** A BOM as an escape, never a literal: an invisible character in a test is a
 *  test that silently stops testing the moment someone's editor strips it. */
const BOM = "\uFEFF"

/** A Storage double: the real one is not the interesting part. */
function fakeStore(value: string | null) {
  return { getItem: () => value, setItem: () => {} }
}

describe("isAttachableTextFile", () => {
  it("takes text/* whatever the name says", () => {
    expect(isAttachableTextFile({ type: "text/plain", name: "whatever" })).toBe(
      true,
    )
    // An unknown text/ subtype is a yes: the byte sniff is the real gate, and a
    // mislabelled binary cannot pass it.
    expect(isAttachableTextFile({ type: "text/x-anything", name: "x" })).toBe(
      true,
    )
  })

  it("takes the structured types browsers report for text", () => {
    for (const type of [
      "application/json",
      "application/x-yaml",
      "application/toml",
      "application/x-sh",
      "application/sql",
      "image/svg+xml",
    ])
      expect(isAttachableTextFile({ type, name: "f" })).toBe(true)
  })

  it("takes a text extension when the type is the useless thing Android gives", () => {
    // The real case: `application/octet-stream` or nothing at all for a .log
    // picked out of Files, where the type carries no information.
    for (const name of [
      "crash.log",
      "notes.md",
      "package-lock.json",
      "Dockerfile",
      "Makefile",
      ".gitignore",
      ".env",
      "main.rs",
      "deploy.sh",
      "README",
    ])
      expect(
        isAttachableTextFile({ name, type: "application/octet-stream" }),
      ).toBe(true)
    expect(isAttachableTextFile({ name: "notes.md", type: "" })).toBe(true)
  })

  it("refuses the types nothing at the far end can read", () => {
    for (const file of [
      { name: "photo.png", type: "image/png" },
      { name: "archive.zip", type: "application/zip" },
      { name: "book.pdf", type: "application/pdf" },
      { name: "sheet.xlsx", type: "application/vnd.ms-excel" },
      { name: "noextension", type: "" },
    ])
      expect(isAttachableTextFile(file)).toBe(false)
  })
})

describe("looksBinary", () => {
  it("refuses a NUL byte", () => {
    expect(looksBinary(enc.encode("a\0b"))).toBe(true)
  })

  it("refuses a control-char crowd (UTF-16LE text, RTF, compressed data)", () => {
    expect(
      looksBinary(new Uint8Array(Array.from({ length: 200 }, () => 1))),
    ).toBe(true)
  })

  it("refuses high-byte binary that the control-rate test cannot see", () => {
    // The classic rename-a-PDF-to-.txt. Its high bytes are NOT controls — they
    // are exactly what UTF-8 text is made of — so this needs an encoding check,
    // not a rate check. Getting this wrong in the other direction rejects every
    // non-English text file, which is why both tests exist.
    const pdf = new Uint8Array([
      ...enc.encode("%PDF-1.7\n"),
      ...Array(60).fill(0x93),
    ])
    expect(looksBinary(pdf)).toBe(true)
    // Valid UTF-8 with the same high bytes, on the other side of the line.
    expect(looksBinary(enc.encode("café — ünïcode ✓"))).toBe(false)
  })

  it("does not call a head that stops mid-character binary", () => {
    // looksBinary sees the leading bytes of a bigger file. Cutting "é" in half
    // is a fact about the cut, not about the file.
    const bytes = enc.encode("é")
    expect(looksBinary(bytes.subarray(0, 1))).toBe(false)
  })

  it("accepts text with tabs, CRLF and form feeds", () => {
    expect(looksBinary(enc.encode("a\tb\r\nc\f\n"))).toBe(false)
  })

  it("accepts real non-ASCII text", () => {
    expect(looksBinary(enc.encode("héllo wörld — ✓ ünïcode"))).toBe(false)
  })

  it("accepts a UTF-8 BOM", () => {
    expect(looksBinary(enc.encode(`${BOM}héllo`))).toBe(false)
  })

  it("accepts a UTF-16 BOM, which the control-rate test alone would reject", () => {
    // FF FE is 50% control bytes on its own. Without the BOM check an
    // otherwise-fine UTF-16 file is refused as binary.
    expect(looksBinary(new Uint8Array([0xff, 0xfe, 0, 0]))).toBe(false)
    expect(looksBinary(new Uint8Array([0xfe, 0xff, 0, 0]))).toBe(false)
  })
})

describe("decodeTextHead", () => {
  it("leaves a file under the cap alone", () => {
    const r = decodeTextHead(enc.encode("hello"), 100)
    expect(r).toEqual({ text: "hello", truncated: false, hadBom: false })
  })

  it("flags and cuts a file over the cap", () => {
    const r = decodeTextHead(enc.encode("abcdefghij"), 4)
    expect(r.text).toBe("abcd")
    expect(r.truncated).toBe(true)
  })

  it("cuts on a UTF-8 boundary rather than emitting half a character", () => {
    // "a€" is 61 E2 82 AC. Cutting at 2 or 3 bytes lands inside the euro sign,
    // and the LAST thing the agent reads is U+FFFD — a mojibake artifact with
    // nothing to do with the user's file.
    for (const cap of [2, 3]) {
      const r = decodeTextHead(enc.encode("a€"), cap)
      expect(r.text).toBe("a")
      expect(r.text).not.toContain("\uFFFD")
      expect(r.truncated).toBe(true)
    }
    // A 4-byte face is the same trap with a longer sequence.
    expect(decodeTextHead(enc.encode("a😀"), 2).text).toBe("a")
  })

  it("keeps a character whose boundary lands exactly on the cut", () => {
    expect(decodeTextHead(enc.encode("a€"), 1).text).toBe("a")
    expect(decodeTextHead(enc.encode("a€"), 4).text).toBe("a€")
  })

  it("strips a UTF-8 BOM and says it did", () => {
    const r = decodeTextHead(enc.encode(`${BOM}héllo`), 100)
    expect(r.text).toBe("héllo")
    expect(r.hadBom).toBe(true)
  })
})

describe("stripBom", () => {
  it("only removes a leading BOM", () => {
    expect(stripBom("x")).toEqual({ text: "x", hadBom: false })
    expect(stripBom(`${BOM}y`)).toEqual({ text: "y", hadBom: true })
    expect(stripBom("y\uFEFF")).toEqual({ text: "y\uFEFF", hadBom: false })
    expect(stripBom("")).toEqual({ text: "", hadBom: false })
  })
})

describe("limits", () => {
  it("falls back to defaults when nothing is configured", () => {
    expect(limitsFromSearch("")).toEqual(DEFAULT_TEXT_LIMITS)
    expect(limitsFromSearch("?room=1")).toEqual(DEFAULT_TEXT_LIMITS)
  })

  it("reads the query knobs", () => {
    expect(
      limitsFromSearch("?maxsendkib=8192&maxinlinekib=32&maxfiles=6"),
    ).toEqual({
      ...DEFAULT_TEXT_LIMITS,
      maxSendKiB: 8192,
      maxInlineKiB: 32,
      maxFiles: 6,
    })
  })

  it("clamps each knob to its OWN ceiling", () => {
    // The ceilings differ on purpose. The send caps are bounded by the relay
    // envelope (16 MiB), so they get room; the inline cap is spent from the
    // model's context window, so it stays short no matter what someone puts in
    // a URL.
    expect(limitsFromSearch("?maxsendkib=999999").maxSendKiB).toBe(
      LIMIT_CEILINGS.maxSendKiB,
    )
    expect(limitsFromSearch("?maxinlinekib=999999").maxInlineKiB).toBe(
      LIMIT_CEILINGS.maxInlineKiB,
    )
    expect(limitsFromSearch("?maxfiles=99").maxFiles).toBe(
      LIMIT_CEILINGS.maxFiles,
    )
    for (const garbage of ["zero", "0", "-5", "", " "]) {
      expect(limitsFromSearch(`?maxsendkib=${garbage}`).maxSendKiB).toBe(
        DEFAULT_TEXT_LIMITS.maxSendKiB,
      )
      expect(limitsFromSearch(`?maxinlinekib=${garbage}`).maxInlineKiB).toBe(
        DEFAULT_TEXT_LIMITS.maxInlineKiB,
      )
    }
  })

  it("keeps the inline budget far below the send ceiling", () => {
    // Not a coincidence: the whole design is that a 3 MB log may be SENT and
    // must not be PASTED. If these ever converge, one of them has stopped doing
    // its job.
    expect(DEFAULT_TEXT_LIMITS.maxInlineKiB).toBeLessThan(
      DEFAULT_TEXT_LIMITS.maxSendKiB,
    )
  })

  it("reads a stored setting, per knob", () => {
    expect(
      limitsFromStorage(fakeStore(JSON.stringify({ maxSendKiB: 250 }))),
    ).toEqual({ ...DEFAULT_TEXT_LIMITS, maxSendKiB: 250 })
    // Malformed JSON and wrong types fall back per knob, never whole.
    expect(limitsFromStorage(fakeStore("{not json"))).toEqual(
      DEFAULT_TEXT_LIMITS,
    )
    expect(
      limitsFromStorage(fakeStore(JSON.stringify({ maxSendKiB: "big" }))),
    ).toEqual(DEFAULT_TEXT_LIMITS)
    expect(limitsFromStorage(null)).toEqual(DEFAULT_TEXT_LIMITS)
  })

  it("prefers the URL over the stored setting", () => {
    const stored = fakeStore(JSON.stringify({ maxSendKiB: 250, maxFiles: 2 }))
    expect(resolveLimits("?maxsendkib=600", stored)).toEqual({
      ...DEFAULT_TEXT_LIMITS,
      maxSendKiB: 600,
      maxFiles: 2,
    })
  })

  it("works where there is no browser", () => {
    // This module is imported by tests and, one day, by a build script.
    expect(deviceLimits()).toEqual(DEFAULT_TEXT_LIMITS)
  })
})

describe("fileRoom", () => {
  const staged = (bytes: number, n: number) =>
    Array.from({ length: n }, () => ({ bytes }))

  it("takes a normal file", () => {
    expect(fileRoom([], { bytes: 4096 })).toEqual({ ok: true })
  })

  it("refuses past the count, naming the count", () => {
    expect(
      fileRoom(staged(1024, DEFAULT_TEXT_LIMITS.maxFiles), { bytes: 1024 }),
    ).toEqual({ ok: false, reason: "count" })
    expect(fileRoomMessage({ ok: false, reason: "count" })).toContain(
      `${DEFAULT_TEXT_LIMITS.maxFiles} files`,
    )
  })

  it("refuses one file over the SEND ceiling, quoting the send knob", () => {
    const r = fileRoom([], {
      bytes: DEFAULT_TEXT_LIMITS.maxSendKiB * 1024 + 1,
    })
    expect(r).toEqual({
      ok: false,
      reason: "file",
      bytes: DEFAULT_TEXT_LIMITS.maxSendKiB * 1024,
    })
    if (r.ok) throw new Error("expected a refusal")
    expect(fileRoomMessage(r)).toContain("?maxsendkib=")
  })

  it("refuses a message whose files are individually fine but jointly too big", () => {
    const limits = {
      maxInlineKiB: 96,
      maxSendKiB: 100,
      maxSendTotalKiB: 180,
      maxFiles: 4,
    }
    expect(
      fileRoom(staged(40 * 1024, 3), { bytes: 40 * 1024 }, limits),
    ).toEqual({ ok: true })
    expect(
      fileRoom(staged(50 * 1024, 3), { bytes: 50 * 1024 }, limits),
    ).toEqual({ ok: false, reason: "total", bytes: 180 * 1024 })
    expect(fileRoomMessage({ ok: false, reason: "total" })).toContain(
      "?maxsendtotalkib=",
    )
  })

  it("measures a file at exactly the ceiling as allowed", () => {
    expect(
      fileRoom([], { bytes: DEFAULT_TEXT_LIMITS.maxSendKiB * 1024 }),
    ).toEqual({ ok: true })
  })
})

describe("willInline", () => {
  it("pastes small files and references big ones", () => {
    expect(willInline(4096)).toBe(true)
    expect(willInline(DEFAULT_TEXT_LIMITS.maxInlineKiB * 1024)).toBe(true)
    expect(willInline(DEFAULT_TEXT_LIMITS.maxInlineKiB * 1024 + 1)).toBe(false)
    expect(willInline(3 * 1024 * 1024)).toBe(false)
  })

  it("is a presentation choice, not a refusal", () => {
    // THE test for this design. A 3 MB log must be sendable and must not be
    // pasted: if these two ever agree, the phone is back to refusing files the
    // machine could have handled with one line of context.
    const big = 3 * 1024 * 1024
    expect(fileRoom([], { bytes: big })).toEqual({ ok: true })
    expect(willInline(big)).toBe(false)
  })
})

/** Framing (the <attached-file name=… bytes=…> wrapper) lives ONLY on the
 *  machine — see extension/src/session/received_files.test.ts. The client sends
 *  `{name, mime, bytes, text}` and nothing else; a second copy of the framing
 *  here would be a second thing to keep in sync and a bundle that ships code no
 *  browser path ever calls. */
describe("captions and failure sentences", () => {
  it("shows name, size, and whether the file will be saved rather than pasted", () => {
    expect(fileCaption({ name: "a.log", bytes: 2048 })).toBe("a.log · 2 KB")
    expect(fileCaption({ name: "a.log", bytes: 2048, saved: true })).toBe(
      "a.log · 2 KB (saved)",
    )
    // Never "0 KB" for an empty file: a receipt that says nothing arrived is a
    // reason to distrust the whole strip.
    expect(fileCaption({ name: "a.log", bytes: 0 })).toBe("a.log · 1 KB")
  })

  it("names the knob in the over-budget sentence", () => {
    // "too big" sends someone to Google; a query parameter they can paste is an
    // answer they can use from the same screen.
    const sentence = fileFailureMessage(
      new FileTooLargeError(96 * 1024),
      "build.log",
      DEFAULT_TEXT_LIMITS,
    )
    expect(sentence).toContain("build.log")
    expect(sentence).toContain("?maxsendkib=")
    expect(
      fileFailureMessage(new UnsupportedFileError("x.bin"), "x.bin"),
    ).toContain("cannot read x.bin as text")
  })
})
