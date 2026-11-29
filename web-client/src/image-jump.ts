/**
 * Finding the pictures.
 *
 * An image lives inside a tool card, and a card carrying a picture looks like
 * every other card until the reader is already standing on it. A session can
 * hold hundreds of them (the one this viewer was built against had 244 image
 * blocks) with nothing in the transcript to say so. So the header carries a
 * count, and one tap walks the window to the nearest one — the same shape as
 * the compaction chip, which exists for the same reason: the row is in the DOM
 * and still might as well be gone.
 *
 * Choosing WHICH image is the whole module. Pure, so the rule gets argued with
 * in a test rather than in a browser at 393 px.
 */

/** Indices (into the full item list) of rows that carry at least one image. */
export function imageRowIndices(items: { images?: number }[]): number[] {
  const out: number[] = []
  for (let i = 0; i < items.length; i++)
    if ((items[i]?.images ?? 0) > 0) out.push(i)
  return out
}

/** Which image row to jump to, given the row the reader is looking at.
 *
 *  - the nearest one wins;
 *  - a tie goes to the OLDER one, because a reader hunting for a picture is
 *    usually scrolling back for it, not forward;
 *  - `cycle` returns the next image after the anchor instead, wrapping to the
 *    oldest. That is what makes a second tap do something visible when the
 *    first target is already on screen — a control that re-centres the row you
 *    are looking at reads as stuck. */
export function pickImageTarget(
  imageIdx: number[],
  anchor: number,
  cycle = false,
): number | null {
  if (imageIdx.length === 0) return null
  if (cycle) {
    const next = imageIdx.find((i) => i > anchor)
    return next ?? imageIdx[0]!
  }
  let best = imageIdx[0]!
  for (const i of imageIdx) {
    const d = Math.abs(i - anchor)
    const bd = Math.abs(best - anchor)
    if (d < bd || (d === bd && i < best)) best = i
  }
  return best
}

/** The chip's label. Zero means the caller hides the control entirely — a
 *  pointer to nothing is worse than no pointer.
 *
 *  Glyph and count only. The header at phone width is ☰ + titles + this +
 *  refresh + end, and the word "images" was what pushed the build stamp into
 *  an ellipsis; the phrase belongs in the accessible name instead. */
export function imageChipLabel(count: number): string {
  return `▣ ${count}`
}

/** The chip's accessible name and tooltip: what the count means, and that it
 *  does something. */
export function imageChipTitle(count: number): string {
  return `${count} ${count === 1 ? "image" : "images"} in this session — tap to jump to the nearest one`
}
