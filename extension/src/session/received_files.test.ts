import { afterEach, describe, expect, it } from "vitest"
import { existsSync, readFileSync, statSync } from "node:fs"
import {
  DEFAULT_MAX_FILE_KIB,
  DEFAULT_MAX_SAVED_KIB,
  DEFAULT_PREVIEW_LINES,
  attachedFileText,
  cutToBytes,
  escapeAttr,
  hasTextAttachments,
  referencedFileText,
  textAttachPolicy,
  textAttachmentBlocks,
  textAttachDir,
  previewOf,
} from "./received_files.js"
import { _contentFromUserMessage } from "./received_images.js"
import type { ClientMessage } from "../protocol/types.js"

type UserMessage = Extract<ClientMessage, { type: "user_message" }>

afterEach(() => {
  // Sweep by PREFIX rather than a hand-kept list. A list is how the next test
  // inherits the last one's settings: forget to add a knob and its value leaks
  // silently into whatever runs after, which reads as a random failure in a
  // module that never read that variable.
  for (const key of Object.keys(process.env))
    if (key.startsWith("UNBIEN_TEXT_ATTACH_")) delete process.env[key]
})

function message(parts: Partial<UserMessage>): UserMessage {
  return {
    type: "user_message",
    id: "m1",
    text: "what do you make of this?",
    ...parts,
  }
}

function file(name: string, text: string, bytes?: number) {
  return { name, bytes: bytes ?? Buffer.byteLength(text, "utf8"), text }
}

describe("textAttachPolicy", () => {
  it("defaults to auto, with the client-matching inline ceiling", () => {
    const p = textAttachPolicy()
    // `auto` is the default because it is the only mode that gets both cases
    // right without the sender knowing which case they are in.
    expect(p.mode).toBe("auto")
    expect(p.maxFileBytes).toBe(DEFAULT_MAX_FILE_KIB * 1024)
    expect(p.maxSavedBytes).toBe(DEFAULT_MAX_SAVED_KIB * 1024)
    expect(p.previewLines).toBe(DEFAULT_PREVIEW_LINES)
  })

  it("takes the knobs, and ignores garbage rather than throwing", () => {
    // A typo in a launchd Environment dict must not stop a paired phone from
    // sending messages; the old default is always a safe answer.
    process.env.UNBIEN_TEXT_ATTACH_MAX_KIB = "512"
    expect(textAttachPolicy().maxFileBytes).toBe(512 * 1024)
    process.env.UNBIEN_TEXT_ATTACH_MAX_SAVED_KIB = "256"
    expect(textAttachPolicy().maxSavedBytes).toBe(256 * 1024)
    for (const garbage of ["0", "-3", "big", ""]) {
      process.env.UNBIEN_TEXT_ATTACH_MAX_KIB = garbage
      expect(textAttachPolicy().maxFileBytes).toBe(DEFAULT_MAX_FILE_KIB * 1024)
    }
    // 0 preview lines is a legitimate setting (no preview at all), so it must
    // survive rather than fall back.
    process.env.UNBIEN_TEXT_ATTACH_PREVIEW_LINES = "0"
    expect(textAttachPolicy().previewLines).toBe(0)
  })

  it("forces a mode only on the exact word, and defaults to auto otherwise", () => {
    for (const mode of ["inline", "reference"] as const) {
      process.env.UNBIEN_TEXT_ATTACH_MODE = mode
      expect(textAttachPolicy().mode).toBe(mode)
    }
    for (const junk of ["Reference", "AUTO", "both", ""]) {
      process.env.UNBIEN_TEXT_ATTACH_MODE = junk
      expect(textAttachPolicy().mode).toBe("auto")
    }
  })
})

describe("hasTextAttachments", () => {
  it("is false for the shapes that existed before files", () => {
    expect(hasTextAttachments(message({}))).toBe(false)
    expect(hasTextAttachments(message({ files: [] }))).toBe(false)
  })

  it("is true when a file rode along", () => {
    expect(hasTextAttachments(message({ files: [file("a.log", "x")] }))).toBe(
      true,
    )
  })
})

describe("textAttachmentBlocks", () => {
  it("produces nothing for a message with no files", () => {
    expect(textAttachmentBlocks(message({ text: "hello" }))).toEqual([])
  })

  it("names the file and its size next to its content", () => {
    const [block] = textAttachmentBlocks(
      message({ files: [file("config.yaml", "replicas: 3\n")] }),
    )
    expect(block).toContain('name="config.yaml"')
    expect(block).toContain('bytes="12"')
    expect(block).toContain("replicas: 3")
  })

  it("frames a file with its name, its size, and the saved path", () => {
    // The contract the model actually reads. Pinned literally because everything
    // downstream — an agent quoting "in config.yaml" — depends on this shape
    // staying put.
    expect(attachedFileText({ name: "a.txt", bytes: 2, text: "hi" })).toBe(
      '<attached-file name="a.txt" bytes="2">\nhi\n</attached-file>',
    )
    expect(
      referencedFileText({ name: "a.txt", bytes: 2, path: "/tmp/a.txt" }),
    ).toContain('saved-as="/tmp/a.txt"')
  })

  it("does not let a filename close the block it is inside", () => {
    const [block] = textAttachmentBlocks(
      message({ files: [file("</attached-file>", "look")] }),
    )
    expect(block.match(/<\/attached-file>/g)).toHaveLength(1)
    expect(block).toContain('name="&lt;/attached-file&gt;"')
    expect(escapeAttr('a"b&c')).toBe("a&quot;b&amp;c")
  })

  it("pastes a small file inline, with no round trip to ask for", () => {
    const [block] = textAttachmentBlocks(
      message({ files: [file("small.log", "alpha\n")] }),
    )
    expect(block).not.toContain("saved-as=")
    expect(block).toContain("alpha")
  })

  it("saves and references a file too big to paste, with a preview", () => {
    process.env.UNBIEN_TEXT_ATTACH_MAX_KIB = "1"
    const big = Array.from({ length: 500 }, (_, i) => `line ${i}`).join("\n")
    const blocks = textAttachmentBlocks(
      message({ id: "auto1", files: [file("build.log", big, big.length)] }),
    )
    expect(blocks).toHaveLength(1)
    expect(blocks[0]).toContain('saved-as="')
    // The preview is what makes the pointer impossible to answer around.
    expect(blocks[0]).toContain("first 20 lines shown")
    expect(blocks[0]).toContain("use read on the saved path above")
    expect(blocks[0]).toContain("line 0")
    expect(blocks[0]).toContain("line 19")
    expect(blocks[0]).not.toContain("line 20")
    expect(blocks[0]).toContain("~500 lines")
  })

  it("trims instead of saving when inline is FORCED", () => {
    // Silent truncation is the failure mode to avoid: an agent that thinks it
    // read a whole file will answer about the part that is missing. Under `auto`
    // this file would have been saved; forcing inline means the honest answer is
    // "here is part of it", said out loud.
    process.env.UNBIEN_TEXT_ATTACH_MODE = "inline"
    process.env.UNBIEN_TEXT_ATTACH_MAX_KIB = "1"
    const big = "x".repeat(5000)
    const blocks = textAttachmentBlocks(
      message({ files: [file("big.log", big, 5000)] }),
    )
    expect(blocks).toHaveLength(1)
    expect(blocks[0]).toContain("is trimmed to the first")
    expect(blocks[0]).not.toContain("saved-as=")
    expect(blocks[0]!.length).toBeLessThan(2000)
  })

  it("refuses to save past the save ceiling, visibly", () => {
    process.env.UNBIEN_TEXT_ATTACH_MODE = "reference"
    process.env.UNBIEN_TEXT_ATTACH_MAX_SAVED_KIB = "1"
    const big = "z".repeat(5000)
    const blocks = textAttachmentBlocks(
      message({ files: [file("huge.log", big, 5000)] }),
    )
    expect(blocks[0]).toContain("save limit and was not included")
    expect(blocks[0]).toContain("huge.log")
  })

  it("cuts at a character boundary, not mid-glyph", () => {
    const text = "a€".repeat(50) // bytes: 61 | E2 82 AC | 61 | E2 82 AC ...
    // A ceiling of 4 lands on the boundary; 2 and 3 land inside the euro sign
    // and must back the whole character out rather than emit U+FFFD.
    expect(cutToBytes(text, 4)).toBe("a€")
    expect(cutToBytes(text, 3)).toBe("a")
    expect(cutToBytes(text, 2)).toBe("a")
    expect(cutToBytes(text, 5)).toBe("a€a")
    expect(cutToBytes("short", 100)).toBe("short")
  })

  it("saves the file that would push the message past its inline allowance", () => {
    // Under the old model this was the second file's last chance and it got a
    // refusal. "Too big to paste" is not "too big to send" — the whole point is
    // that the allowance governs context, not delivery.
    process.env.UNBIEN_TEXT_ATTACH_MAX_TOTAL_KIB = "1"
    const blocks = textAttachmentBlocks(
      message({
        id: "m2",
        files: [
          file("one.log", "y".repeat(900), 900),
          file("two.log", "z".repeat(900), 900),
        ],
      }),
    )
    expect(blocks).toHaveLength(2)
    expect(blocks[0]).not.toContain("saved-as=")
    expect(blocks[1]).toContain('name="two.log"')
    expect(blocks[1]).toContain('saved-as="')
    expect(blocks[1]).not.toContain("was not included")
  })

  it("previews at most what fits the byte cap, and counts what it showed", () => {
    const { preview, lineCount } = previewOf(
      "x".repeat(200) + "\n".repeat(60),
      50,
    )
    expect(Buffer.byteLength(preview, "utf8")).toBeLessThanOrEqual(4096)
    // A block claiming 50 lines and showing 12 is a small lie in the one place
    // the agent is deciding whether to open the file.
    expect(lineCount).toBe(preview.split("\n").length)
    expect(previewOf("a\nb", 0).preview).toBe("")
  })

  it("says so when a file arrives with no name", () => {
    const blocks = textAttachmentBlocks(
      message({
        files: [{ name: "", bytes: 2, text: "hi" } as never],
      }),
    )
    expect(blocks[0]).toContain("has no filename and was not included")
  })

  it("saves and references instead of pasting, under reference mode", () => {
    process.env.UNBIEN_TEXT_ATTACH_MODE = "reference"
    const blocks = textAttachmentBlocks(
      message({ files: [file("huge.log", "line\n".repeat(500))] }),
    )
    expect(blocks).toHaveLength(1)
    expect(blocks[0]).toContain("use read on the saved path above")
    const saved = /saved-as="([^"]+)"/.exec(blocks[0]!)?.[1]
    expect(saved).toBeTruthy()
    expect(saved!.startsWith(textAttachDir())).toBe(true)
    expect(readFileSync(saved!, "utf8")).toContain("line")
    // 0600: these are someone's logs, sitting in a world-readable temp root.
    expect(statSync(saved!).mode & 0o777).toBe(0o600)
    expect(existsSync(saved!)).toBe(true)
  })

  it("names saved copies from the message id, never from the filename", () => {
    // A filename is attacker-supplied text from someone else's phone: "../../.
    // ssh/id_rsa" must not steer where bytes land on this machine.
    process.env.UNBIEN_TEXT_ATTACH_MODE = "reference"
    const blocks = textAttachmentBlocks(
      message({ id: "abc", files: [file("../../evil/name.txt", "x")] }),
    )
    const saved = /saved-as="([^"]+)"/.exec(blocks[0]!)?.[1]
    expect(saved).toContain("abc-file0")
    expect(saved).not.toContain("evil")
    expect(saved!.startsWith(textAttachDir())).toBe(true)
  })
})

describe("_contentFromUserMessage with files", () => {
  it("leaves a text-only message exactly as it was", () => {
    // The regression that matters most: the common path must stay a plain
    // string, byte-identical to before attachments existed.
    expect(_contentFromUserMessage(message({ text: "hello" }))).toBe("hello")
  })

  it("puts the files before the question, and the images before those", () => {
    const content = _contentFromUserMessage(
      message({
        text: "why is this failing?",
        images: [{ data: "QUJD", mime: "image/png" }],
        files: [file("build.log", "FAILED")],
      }),
    )
    expect(typeof content).not.toBe("string")
    const blocks = content as Array<{ type: string; text?: string }>
    expect(blocks.map((b) => b.type)).toEqual(["image", "text", "text"])
    expect(blocks[1]!.text).toContain('name="build.log"')
    // The user's own text LAST: the model should not have to skip 200 lines of
    // log to find out what it was asked.
    expect(blocks[2]).toEqual({ type: "text", text: "why is this failing?" })
  })

  it("works with files and no images", () => {
    const content = _contentFromUserMessage(
      message({ text: "explain", files: [file("a.md", "# hi")] }),
    ) as Array<{ type: string; text?: string }>
    expect(content.map((b) => b.type)).toEqual(["text", "text"])
    expect(content[0]!.text).toContain("# hi")
  })
})
