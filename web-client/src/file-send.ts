import {
  DEFAULT_TEXT_LIMITS,
  FileTooLargeError,
  UnsupportedFileError,
  decodeTextHead,
  looksBinary,
  willInline,
  type TextLimits,
  type WireFile,
} from "./file-attach.js"

/**
 * `File` → the bytes the wire wants. The thin half of text attachment, mirroring
 * `image-send.ts`: this file touches a `File` and makes no decisions — every
 * limit, gate and sentence lives in `file-attach.ts`, where it can be tested.
 */

/** One staged text file: what will be sent, plus what the chip has to show. */
export type TextAttachment = {
  wire: WireFile
  /** Source size — what the send limits are measured against. */
  bytes: number
  /** Whether this one is likely to be pasted into context rather than saved as
   *  a file the agent reads. Advisory (the machine decides); shown because the
   *  sender should not find out after the fact. */
  inline: boolean
}

/**
 * Read one picked file into the shape the wire wants.
 *
 * Only the first `maxSendKiB + 1` bytes are read, for two reasons that are not
 * the same reason. The obvious one is memory: a phone's file picker will happily
 * hand over a 2 GB download and `arrayBuffer()` would oblige. The subtler one is
 * that the limit must be measured against bytes actually read rather than
 * `file.size`, because Android's content-URI picker reports `size` as 0 for some
 * providers — a budget checked against a lying `size` is no budget at all. The
 * extra byte is what distinguishes "exactly at the cap" from "over it".
 *
 * Note what is NOT here: any decision about inlining. Reading the file and
 * sending it are the same act whether the model will see its text or its path,
 * and a browser is the wrong place to decide what someone else's context window
 * should hold.
 */
export async function prepareTextFile(
  file: File,
  limits: TextLimits = DEFAULT_TEXT_LIMITS,
): Promise<TextAttachment> {
  const cap = limits.maxSendKiB * 1024
  const buffer = await file.slice(0, cap + 1).arrayBuffer()
  const bytes = new Uint8Array(buffer)
  if (bytes.length > cap) throw new FileTooLargeError(cap)
  if (bytes.length === 0) throw new UnsupportedFileError(file.name)
  if (looksBinary(bytes)) {
    throw new UnsupportedFileError(
      `${file.name}${file.type ? ` (${file.type})` : ""}`,
    )
  }
  const { text } = decodeTextHead(bytes, cap)
  const realBytes = file.size || bytes.length
  return {
    wire: {
      name: file.name,
      ...(file.type ? { mime: file.type } : {}),
      bytes: realBytes,
      text,
    },
    bytes: realBytes,
    inline: willInline(realBytes, limits),
  }
}

/** Is this picked file an image (leave it to `stageImages`) rather than a text
 *  file? Type first, then the name, because a phone hands `image/jpeg` for a
 *  file named `photo` and the name tells you nothing. */
export function isImageFile(file: { name?: string; type?: string }): boolean {
  if (typeof file.type === "string" && file.type.startsWith("image/"))
    return true
  return /\.(png|jpe?g|webp|gif|heic|heif|avif|bmp)$/i.test(file.name ?? "")
}
