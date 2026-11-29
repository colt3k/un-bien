/**
 * Finding the pictures (design: image references).
 *
 * The complaint this exists for was not "the link is broken" — it was "I did
 * not know there WERE pictures, or where to look." So the header counts them
 * and one tap walks the window to one. These are the rules that decide which.
 */
import { describe, expect, it } from "vitest"
import { imageChipLabel, imageChipTitle, imageRowIndices, pickImageTarget } from "../src/image-jump.js"

describe("imageRowIndices", () => {
  it("names the rows carrying images, oldest first", () => {
    expect(imageRowIndices([{ images: 0 }, { images: 1 }, {}, { images: 2 }])).toEqual([1, 3])
  })

  it("is empty for a session with no pictures, which hides the chip", () => {
    expect(imageRowIndices([{ images: 0 }, {}])).toEqual([])
  })
})

describe("pickImageTarget", () => {
  const images = [26, 123, 212]

  it("jumps to the nearest one, not the newest one", () => {
    // The reader is at row 130: the picture at 123 is two screens away, the
    // one at 212 is far below. Newest-first would send them the wrong way.
    expect(pickImageTarget(images, 130)).toBe(123)
    expect(pickImageTarget(images, 20)).toBe(26)
  })

  it("breaks a tie toward the older picture", () => {
    // 100 is exactly between 26 and 174. A reader hunting for a picture is
    // usually scrolling back for it.
    expect(pickImageTarget([26, 174], 100)).toBe(26)
  })

  it("cycles when the nearest is already on screen", () => {
    // A second tap that re-centres the row in view reads as a stuck control.
    expect(pickImageTarget(images, 123, true)).toBe(212)
  })

  it("wraps around at the newest", () => {
    expect(pickImageTarget(images, 212, true)).toBe(26)
  })

  it("returns null when there is nothing to jump to", () => {
    expect(pickImageTarget([], 5)).toBeNull()
  })
})

describe("imageChipLabel", () => {
  it("is glyph and count only — the header has no room for the word",
    () => {
      // At 393 px the header is ☰ + titles + this + refresh + end. "images"
      // was what pushed the build stamp into an ellipsis.
      expect(imageChipLabel(1)).toBe("▣ 1")
      expect(imageChipLabel(11)).toBe("▣ 11")
    })

  it("puts the meaning in the accessible name instead", () => {
    expect(imageChipTitle(1)).toContain("1 image in this session")
    expect(imageChipTitle(11)).toContain("11 images in this session")
  })
})
