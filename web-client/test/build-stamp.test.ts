/**
 * The build stamp, in the form the header can show.
 *
 * The stamp exists because a phone pinned to a cached bundle and a machine
 * without the feature look identical on screen. A stamp that ellipsises to
 * `20261128-174832-5…` answers nothing, so the short form drops the part a
 * reader never compares.
 */
import { describe, expect, it } from "vitest"
import { buildStamp, shortStamp } from "../src/build-stamp.js"

describe("shortStamp", () => {
  it("drops the date, which is never how two builds are told apart", () => {
    expect(shortStamp("20261128-174832-5500")).toBe("174832-5500")
  })

  it("keeps the process suffix, which is what separates two builds from the same second-scale clock", () => {
    expect(shortStamp("20261128-174832-5500")).not.toBe(
      shortStamp("20261128-174832-9999"),
    )
  })

  it("leaves an unstampable build (vite dev) alone", () => {
    expect(shortStamp("dev")).toBe("dev")
    expect(shortStamp("")).toBe("")
  })

  it("does not invent an empty label for a date-only stamp", () => {
    expect(shortStamp("20261128-")).toBe("20261128-")
  })
})

describe("buildStamp", () => {
  it("says `dev` when no stamp was injected, which is the tell that a phone cannot be looking at this page", () => {
    // The test run injects nothing, so this is the branch under test.
    expect(buildStamp()).toBe("dev")
  })
})
