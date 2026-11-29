/**
 * Which client build this page is running.
 *
 * WHY THIS EXISTS. A phone pinned to a cached bundle and a machine that never
 * sent the feature look IDENTICAL on screen: in both cases the reader sees a
 * tool card with no image link. Nothing on the page distinguishes them, so the
 * only way to tell them apart was to rebuild, ask the reader to reload, and
 * hope. `build-swap.sh` stamps each build with the name of the directory it
 * built into, Vite inlines that as `__UNBIEN_BUILD__`, and the header prints
 * it. One glance answers "which build is this device running?".
 *
 * `dev` means the page came from `vite dev` (no stamp injected), which is
 * itself useful: a dev page is served from source and cannot be reached from
 * another device at all, so it is never what a phone is showing.
 */

declare const __UNBIEN_BUILD__: string | undefined

/** The stamp for this bundle, or `dev` when none was injected. */
export function buildStamp(): string {
  // `typeof` rather than a bare read: an undeclared identifier throws, and a
  // missing define must not take the whole client down.
  return typeof __UNBIEN_BUILD__ === "string" && __UNBIEN_BUILD__
    ? __UNBIEN_BUILD__
    : "dev"
}

/** The stamp in the form the header can actually show on a phone.
 *
 *  `20261128-174832-5500` is the honest name — it is the build directory — but
 *  at 393 px it ellipsises to `20261128-174832-5…`, which answers nothing. The
 *  date is the part a reader never compares: two builds being told apart is a
 *  matter of the time and the process suffix. The full stamp stays in the
 *  element's title, and in the build directory on disk. */
export function shortStamp(stamp: string): string {
  const withoutDate = stamp.replace(/^\d{8}-/, "")
  return withoutDate || stamp
}
