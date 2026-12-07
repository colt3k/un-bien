/**
 * A renderable error page for `vite preview` — so a failure on a phone looks
 * like a failure instead of like a downloaded file.
 *
 * WHY THIS EXISTS
 * Vite's preview server ends an unmatched request with
 * `res.statusCode = 404; res.end()` (its `notFoundMiddleware`): no
 * `Content-Type`, no body. WebKit — iOS Safari, and every other browser on
 * iOS, since they are all WebKit — will not render a response that is not
 * HTML. It hands it to QuickLook as a file, and with no filename in the URL it
 * names that file `document.txt`. So the entire symptom on an iPad was: a
 * bodiless 404 arriving as a text document you can open in the Files app.
 * Chrome on Android prints the same response in the tab, which is why the same
 * broken deployment reads as "works on Android, downloads a file on the iPad".
 *
 * Same shape, same cause: the relay's TLS front answers a plain GET with
 * `400 text/plain` ("Connection header did not include 'upgrade'") — also a
 * `document.txt`. That one lives in `relay/`, not here; the page below is what
 * this server can control.
 *
 * WHAT THIS COVERS, AND WHAT IT CANNOT
 * It covers anything `vite preview` answers: a mistyped path, a stale asset
 * name after a rebuild, a missing `dist/`. It CANNOT cover a request that never
 * reaches this process: when the preview is down entirely, `tailscale serve`
 * answers `502` with an empty body and no Content-Type, and the tablet gets the
 * same mystery document. Keeping the process up is `scripts/web-service.sh`;
 * this is the part that makes the remaining failures say what they are.
 *
 * SCOPE: navigation-shaped requests only. A JS module that 404s must stay an
 * honest bodiless 404 — this repo deliberately dropped the SPA fallback
 * (vite.config.ts, `appType: "mpa"`) so that a missing chunk fails as a 404
 * rather than as HTML-with-200 parsed as a module
 * (`SyntaxError: Unexpected token '<'`). Rewriting every 404 into HTML would
 * put that undebuggable failure back, for the one request type where a
 * machine, not a human, is the reader.
 *
 * Used from vite.config.ts via the `configurePreviewServer` POST hook — the
 * function the hook returns runs after vite has installed its own middlewares
 * and just before it installs its index.html/404 handlers. That position is not
 * a style preference; see the ordering note on `errorPageMiddleware`.
 */
import { realpathSync, statSync } from "node:fs"
import type { IncomingMessage, ServerResponse } from "node:http"

/**
 * Which build is being served, read from the served directory's real path.
 *
 * `dist` is a symlink maintained by scripts/build-swap.sh, so resolving it
 * answers the question with the truth rather than with a build-time env var
 * that may no longer match what is on disk. Read per request: the swap is
 * atomic, so one long-lived server can serve two builds back to back and must
 * report the one it is serving NOW.
 *
 * The directory is `dist.build-<stamp>` and the stamp is what the client's own
 * header prints (`src/build-stamp.ts`, from `__UNBIEN_BUILD__`), so the stamp
 * is what gets reported here too — a reader comparing the footer of this page
 * to the header of the app is then comparing the same string. A plain
 * `vite build` into `dist` has no stamp, and says so.
 */
export function servedBuild(distDir: string): {
  build: string
  stamp: string
  builtAt: string | null
} {
  try {
    const real = realpathSync(distDir)
    const build = real.split("/").filter(Boolean).pop() ?? "(unknown)"
    const stamp = /^dist\.build-(.+)$/.exec(build)?.[1] ?? build
    let builtAt: string | null = null
    try {
      builtAt = statSync(`${real}/index.html`).mtime.toISOString()
    } catch {
      /* no index.html — the page says so itself */
    }
    return { build, stamp, builtAt }
  } catch {
    // dist/ is gone or is a dangling symlink: preview still starts (a plugin
    // registers configurePreviewServer, which suppresses vite's own
    // "directory does not exist" exit), and every path 404s. Say that.
    return {
      build: "(missing)",
      stamp: "(no build — dist/ is missing)",
      builtAt: null,
    }
  }
}

/**
 * Should this request get an HTML error page?
 *
 * `Sec-Fetch-Dest` is sent by every current browser and is the reliable bit:
 * `document` is a top-level navigation (a human typing or tapping a link),
 * while `script` is a module load and `empty` is a fetch(). Anything that
 * declares itself as neither of those gets the honest bodiless 404 vite gives
 * it. With no `Sec-Fetch-Dest` at all (curl, odd clients) fall back to `Accept`.
 */
export function wantsHtml(req: IncomingMessage): boolean {
  if (req.method !== "GET" && req.method !== "HEAD") return false
  const dest = req.headers["sec-fetch-dest"]
  if (typeof dest === "string" && dest !== "") {
    return dest === "document" || dest === "iframe"
  }
  const accept = req.headers.accept
  if (typeof accept !== "string" || accept === "") return true
  return accept.includes("text/html") || accept.includes("*/*")
}

/** The URL is attacker-controlled and lands in the page: escape it. */
function esc(s: string): string {
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}

const TITLE: Record<number, string> = {
  400: "Bad request",
  403: "Not allowed",
  404: "Nothing here",
  500: "Server error",
  502: "Bad gateway",
  503: "Unavailable",
}

export function renderErrorPage(
  req: IncomingMessage,
  status: number,
  distDir: string,
): string {
  const { stamp, builtAt } = servedBuild(distDir)
  const url = esc(req.url ?? "")
  const title = TITLE[status] ?? "Not available"
  return `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <meta name="theme-color" content="#101014" />
    <title>${status} ${title}</title>
    <style>
      body {
        background: #101014;
        color: #e8e8ea;
        font: 15px/1.5 -apple-system, system-ui, sans-serif;
        margin: 0;
        padding: 3rem 1.25rem;
      }
      main {
        max-width: 34rem;
        margin: 0 auto;
      }
      h1 {
        font-size: 1.3rem;
        margin: 0 0 0.25rem;
      }
      .code {
        color: #8a8a93;
        font-variant-numeric: tabular-nums;
      }
      code,
      .path {
        font-family: ui-monospace, monospace;
        font-size: 0.9rem;
      }
      .path {
        background: #1b1b21;
        border-left: 2px solid #4a4a55;
        display: block;
        margin: 1rem 0;
        overflow-wrap: anywhere;
        padding: 0.6rem 0.75rem;
      }
      ul {
        color: #b6b6bf;
        padding-left: 1.1rem;
      }
      li {
        margin: 0.35rem 0;
      }
      a {
        color: #7fb2ff;
      }
      footer {
        border-top: 1px solid #26262e;
        color: #7a7a85;
        font-size: 0.8rem;
        margin-top: 2rem;
        padding-top: 0.75rem;
      }
    </style>
  </head>
  <body>
    <main>
      <h1>${title} <span class="code">(${status})</span></h1>
      <p>There is no page at:</p>
      <p class="path">${url}</p>
      <ul>
        <li>The client is at <a href="/">/</a> — nothing else to add to it.</li>
        <li>
          The relay is not a web page. It lives on its own port and only speaks
          WebSocket; opening it in a browser gives you a bare error, and on iOS
          that error arrives as a downloaded <code>document.txt</code>.
        </li>
        <li>
          If this appeared after a rebuild, this tab is asking for a file that
          no longer exists — reload <a href="/">/</a> to pick up the new names.
        </li>
      </ul>
      <footer>
        serving build <code>${esc(stamp)}</code>${builtAt ? `, index.html ${esc(builtAt)}` : ""}
      </footer>
    </main>
  </body>
</html>
`
}

/** True when the response is about to be unreadable by a browser: an error
 *  status with no content type of its own. A response that already declared a
 *  type was written by something that knew what it was serving. */
function isBodilessError(res: ServerResponse): boolean {
  return res.statusCode >= 400 && !res.hasHeader("content-type")
}

/**
 * Wrap `res.end` so a bodiless error becomes a page.
 *
 * ORDERING IS THE WHOLE IMPLEMENTATION. This works by wrapping `res.end`, and a
 * wrapper only sees the call if it is the LAST thing to wrap — whoever assigns
 * `res.end` last owns the call. Registering this from the body of
 * `configurePreviewServer` puts it EARLY in the chain, and vite's preview then
 * installs `@polka/compression` (vite/dist/node/chunks/config.js: `app.use(...)`
 * right after the configurePreviewServer hook loop), which patches `res.end` on
 * top of ours. Result: nothing happened, and it was invisible — curl sends no
 * `Accept-Encoding`, so compression skipped the request and the page appeared;
 * `tailscale serve` does send one, so compression wrapped the response and the
 * rewrite silently vanished. A local fix that does not reproduce through the
 * edge is the trap this comment exists to mark.
 *
 * The fix is to register from the hook's RETURNED function (the post hook):
 * that runs after compression, sirv and the html fallback, and before vite's
 * own `indexHtmlMiddleware`/`notFoundMiddleware`. So we wrap last, and still
 * never displace the handlers that serve clean-URL `.html` files.
 *
 * Returns a connect middleware; vite.config.ts installs it in that position.
 */
export function errorPageMiddleware(distDir: string) {
  return function unbienErrorPage(
    req: IncomingMessage,
    res: ServerResponse,
    next: (err?: unknown) => void,
  ): void {
    if (!wantsHtml(req)) return next()

    // `res.end` has three overloads (cb / chunk+cb / chunk+encoding+cb);
    // `Parameters<…>` resolves only the last, and we forward verbatim either
    // way, so the tuple is treated as opaque and handed straight back.
    const original = (
      res.end as unknown as (...args: unknown[]) => ServerResponse
    ).bind(res)

    res.end = ((...args: unknown[]) => {
      if (!isBodilessError(res) || res.headersSent) return original(...args)

      const html = renderErrorPage(req, res.statusCode, distDir)
      const body = Buffer.from(html, "utf8")
      res.setHeader("Content-Type", "text/html; charset=utf-8")
      res.setHeader("Content-Length", String(body.length))
      // A phone caches what it can render. A cached error page is how a
      // five-minute outage keeps haunting a home-screen icon after the fix.
      res.setHeader("Cache-Control", "no-store")
      // HEAD must not carry a body; the headers above still tell the client
      // what a GET would have returned.
      if (req.method === "HEAD") return original()
      return original(body)
    }) as typeof res.end

    next()
  }
}

/** `X-Unbien-Build: <stamp>` on every response this server sends, so `curl -I`
 *  answers "which build is live?" without reading the symlink by hand. Set
 *  first in the chain; nothing downstream overwrites it.
 *
 *  The value is scrubbed to printable ASCII because a header is not prose: a
 *  non-ASCII byte throws `ERR_INVALID_CHAR` out of `setHeader`, and that throw
 *  happens while Node is handling the request, so it takes the connection down
 *  as an uncaught exception. The one case where it would have bitten every
 *  single request is the one where you most need the server to answer — no
 *  build on disk, where the human-readable stamp is the string
 *  `(no build — dist/ is missing)` and the em dash is illegal in a header.
 *  Caught by the socket-level test, which is why those tests go over a real
 *  socket instead of a stub. */
export function buildHeaderMiddleware(distDir: string) {
  return function unbienBuildHeader(
    _req: IncomingMessage,
    res: ServerResponse,
    next: (err?: unknown) => void,
  ): void {
    if (!res.hasHeader("x-unbien-build")) {
      res.setHeader(
        "X-Unbien-Build",
        servedBuild(distDir).stamp.replace(/[^\x20-\x7e]/g, "-"),
      )
    }
    next()
  }
}
