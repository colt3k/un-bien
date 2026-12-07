/**
 * The preview error page, exercised over a real socket.
 *
 * These go through `node:http` rather than stubbed req/res objects because the
 * thing that broke was the HEADERS. WebKit decides to download `document.txt`
 * from the ABSENCE of a `Content-Type` on an error response, and a stub would
 * let a middleware set one on an object nothing downstream inspects. A real
 * `ServerResponse` makes "a browser could have rendered this" a claim about
 * bytes on a wire.
 *
 * The downstream handler stands in for vite's own `notFoundMiddleware`, which
 * is verbatim `res.statusCode = 404; res.end()` — the source of the tablet's
 * mystery document.
 */
import { describe, expect, it } from "vitest"
import http from "node:http"
import {
  mkdtempSync,
  mkdirSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import type { AddressInfo } from "node:net"
import {
  buildHeaderMiddleware,
  errorPageMiddleware,
  renderErrorPage,
  servedBuild,
  wantsHtml,
} from "../scripts/preview-error-page.js"

type Req = http.IncomingMessage
type Res = http.ServerResponse
type Next = (err?: unknown) => void
type Downstream = (req: Req, res: Res, next: Next) => void

const NAV = {
  accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
  "sec-fetch-dest": "document",
  "sec-fetch-mode": "navigate",
}

/** A build directory of the shape scripts/build-swap.sh leaves behind: `dist`
 *  is a symlink onto `dist.build-<stamp>`. Built in a temp dir so the tests do
 *  not depend on this checkout having been built — CI has no dist/. */
function fakeBuild(stamp: string): { distDir: string; root: string } {
  const root = mkdtempSync(join(tmpdir(), "unbien-preview-page-"))
  const real = join(root, `dist.build-${stamp}`)
  mkdirSync(real, { recursive: true })
  writeFileSync(join(real, "index.html"), "<!doctype html><title>app</title>")
  const distDir = join(root, "dist")
  symlinkSync(`dist.build-${stamp}`, distDir)
  return { distDir, root }
}

/** A path with no build behind it at all — dangling symlink territory. */
const NO_BUILD = join(tmpdir(), "unbien-preview-page-does-not-exist", "dist")

async function serveOnce(
  distDir: string,
  path: string,
  headers: Record<string, string> = NAV,
  method = "GET",
  downstream: Downstream = (_req, res) => {
    // vite's notFoundMiddleware, copied.
    res.statusCode = 404
    res.end()
  },
  /** Installed BEFORE the middleware under test, i.e. earlier in the chain —
   *  what vite's compression middleware does to us in production. */
  pre?: (req: Req, res: Res, next: Next) => void,
): Promise<{
  status: number
  headers: http.IncomingHttpHeaders
  body: string
}> {
  const mw = errorPageMiddleware(distDir)
  const header = buildHeaderMiddleware(distDir)
  const server = http.createServer((req, res) => {
    header(req, res, () => {
      const run = () => mw(req, res, () => downstream(req, res, () => {}))
      if (pre) pre(req, res, run)
      else run()
    })
  })
  await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok))
  const port = (server.address() as AddressInfo).port
  try {
    return await new Promise((ok, fail) => {
      const r = http.request(
        { host: "127.0.0.1", port, path, method, headers },
        (res) => {
          const chunks: Buffer[] = []
          res.on("data", (d) => chunks.push(Buffer.from(d)))
          res.on("end", () =>
            ok({
              status: res.statusCode ?? 0,
              headers: res.headers,
              body: Buffer.concat(chunks).toString("utf8"),
            }),
          )
        },
      )
      r.on("error", fail)
      r.end()
    })
  } finally {
    await new Promise<void>((ok) => server.close(() => ok()))
  }
}

describe("a 404 a tablet can read", () => {
  it("answers a navigation with HTML instead of a bodiless 404", async () => {
    const r = await serveOnce(NO_BUILD, "/nope")
    expect(r.status).toBe(404) // the STATUS stays honest; only the body changes
    expect(r.headers["content-type"]).toContain("text/html")
    expect(r.body).toContain("Nothing here")
    expect(r.body).toContain("/nope")
  })

  it("keeps the status code it was given, including 500", async () => {
    const r = await serveOnce(NO_BUILD, "/boom", NAV, "GET", (_req, res) => {
      res.statusCode = 500
      res.end()
    })
    expect(r.status).toBe(500)
    expect(r.headers["content-type"]).toContain("text/html")
    expect(r.body).toContain("Server error")
  })

  it("refuses to let a phone cache the failure", async () => {
    const r = await serveOnce(NO_BUILD, "/gone")
    expect(r.headers["cache-control"]).toBe("no-store")
  })

  it("says so when there is no build at all", async () => {
    const r = await serveOnce(NO_BUILD, "/")
    expect(r.body).toContain("dist/ is missing")
    // The prose has an em dash in it; a header value may not. Before the
    // scrub, this exact case threw ERR_INVALID_CHAR inside the request and
    // killed the connection — the error path was itself the outage.
    expect(r.headers["x-unbien-build"]).toBe("(no build - dist/ is missing)")
    expect(r.status).toBe(404)
  })

  it("names the build it IS serving, in the same form the app header prints", async () => {
    const { distDir, root } = fakeBuild("20261128-175514-7976")
    try {
      const r = await serveOnce(distDir, "/index.htm")
      expect(r.body).toContain("20261128-175514-7976")
      expect(r.headers["x-unbien-build"]).toBe("20261128-175514-7976")
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })
})

describe("what stays an honest bodiless 404", () => {
  it("leaves a module request alone — no HTML where JS was expected", async () => {
    const r = await serveOnce(NO_BUILD, "/assets/index-CHLD0zMU.js", {
      accept: "*/*",
      "sec-fetch-dest": "script",
      "sec-fetch-mode": "no-cors",
    })
    expect(r.status).toBe(404)
    expect(r.headers["content-type"]).toBeUndefined()
    expect(r.body).toBe("")
  })

  it("leaves a fetch() alone", async () => {
    const r = await serveOnce(NO_BUILD, "/api-ish", {
      accept: "*/*",
      "sec-fetch-dest": "empty",
      "sec-fetch-mode": "cors",
    })
    expect(r.headers["content-type"]).toBeUndefined()
    expect(r.body).toBe("")
  })

  it("does not touch a response that already declared a type", async () => {
    const r = await serveOnce(NO_BUILD, "/plain", NAV, "GET", (_req, res) => {
      // What the relay answers on :3443; deliberate, so deliberate stands.
      res.statusCode = 400
      res.setHeader("Content-Type", "text/plain; charset=utf-8")
      res.end("Connection header did not include 'upgrade'")
    })
    expect(r.status).toBe(400)
    expect(r.headers["content-type"]).toContain("text/plain")
    expect(r.body).toBe("Connection header did not include 'upgrade'")
  })

  it("does not touch a success", async () => {
    const r = await serveOnce(NO_BUILD, "/", NAV, "GET", (_req, res) => {
      res.statusCode = 200
      res.setHeader("Content-Type", "text/html")
      res.end("<!doctype html><title>app</title>")
    })
    expect(r.status).toBe(200)
    expect(r.body).toBe("<!doctype html><title>app</title>")
  })
})

describe("HEAD", () => {
  it("describes the page it would have sent, and sends no body", async () => {
    const { distDir, root } = fakeBuild("20260101-000000-1")
    try {
      const head = await serveOnce(distDir, "/x", NAV, "HEAD")
      const get = await serveOnce(distDir, "/x", NAV, "GET")
      expect(head.status).toBe(404)
      expect(head.headers["content-type"]).toContain("text/html")
      expect(head.body).toBe("")
      expect(head.headers["content-length"]).toBe(
        String(Buffer.byteLength(get.body, "utf8")),
      )
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })
})

describe("ordering: someone else also wants res.end", () => {
  /**
   * vite's preview installs `@polka/compression` AFTER the
   * configurePreviewServer hook body runs, and compression patches `res.end`
   * itself — discarding whatever wrapper was there before.
   *
   * This is the bug that hid the whole feature: registered too early, the
   * rewrite worked from curl (curl sends no `Accept-Encoding`, so compression
   * skipped the request) and did nothing through `tailscale serve`, which does
   * send one. The fix is registering from the hook's returned post hook so the
   * wrap lands last; this test pins that property down by putting a wrapper in
   * front of us the way compression does.
   */
  it("survives a middleware that took over res.end before we got there", async () => {
    const takeover = (req: Req, res: Res, next: Next) => {
      const realEnd = http.ServerResponse.prototype.end.bind(res)
      // Deliberately NOT forwarding to any existing wrapper: that is what
      // silently un-wires a wrapper installed earlier.
      res.end = ((...args: unknown[]) =>
        realEnd(...(args as Parameters<typeof realEnd>))) as typeof res.end
      next()
    }
    const r = await serveOnce(
      NO_BUILD,
      "/index.htm",
      { ...NAV, "accept-encoding": "gzip" },
      "GET",
      undefined,
      takeover,
    )
    expect(r.status).toBe(404)
    expect(r.headers["content-type"]).toContain("text/html")
    expect(r.body).toContain("Nothing here")
  })
})

describe("the vite config registers it in the right place", () => {
  /**
   * The ordering fix lives in vite.config.ts, not in this module — so a test
   * that only exercises this module could stay green while someone moved the
   * registration back into the hook body and broke the tablet again. This reads
   * the actual plugin: the error responder must arrive from the RETURNED post
   * hook, never during the hook body.
   */
  it("installs the responder from the post hook, not the hook body", async () => {
    const { default: viteConfig } = await import("../vite.config.js")
    // Loosely typed on purpose. PluginOption nests arrays, promises and
    // aliases that disagree on `name`; pushing it through the checker is slow
    // (TS2589) and unreadable, and this test only needs to know WHICH of two
    // moments in time a middleware gets registered in.
    type Hook = ((server: unknown) => unknown) | undefined
    type LoosePlugin = { name?: string; configurePreviewServer?: Hook }
    const plugins: LoosePlugin[] = []
    for (const entry of (viteConfig.plugins as unknown[] | undefined) ?? []) {
      if (Array.isArray(entry)) plugins.push(...(entry as LoosePlugin[]))
      else if (entry) plugins.push(entry as LoosePlugin)
    }
    const plugin = plugins.find((p) => p?.name === "unbien-error-pages")
    expect(plugin, "the unbien-error-pages plugin is configured").toBeDefined()

    const installed: string[] = []
    const server = {
      middlewares: {
        use: (fn: { name?: string }) => {
          installed.push(fn.name || "(anonymous)")
        },
      },
    }

    const post = plugin?.configurePreviewServer?.(server)

    expect(installed).toContain("unbienBuildHeader")
    expect(installed).not.toContain("unbienErrorPage")
    expect(typeof post).toBe("function")

    ;(post as () => void)()
    expect(installed).toContain("unbienErrorPage")
  })
})

describe("wantsHtml", () => {
  const req = (headers: Record<string, string>): http.IncomingMessage =>
    ({ method: "GET", headers }) as http.IncomingMessage

  it("serves a navigation", () => {
    expect(wantsHtml(req(NAV))).toBe(true)
  })
  it("serves a client that says nothing about itself (curl sends Accept: */*)", () => {
    expect(wantsHtml(req({ accept: "*/*" }))).toBe(true)
    expect(wantsHtml(req({}))).toBe(true)
  })
  it("will not rewrite a script, a worker, or a fetch", () => {
    for (const dest of ["script", "worker", "empty", "style"]) {
      expect(wantsHtml(req({ accept: "*/*", "sec-fetch-dest": dest }))).toBe(
        false,
      )
    }
  })
  it("will not rewrite anything that is not a GET/HEAD", () => {
    const post = {
      method: "POST",
      headers: NAV,
    } as unknown as http.IncomingMessage
    expect(wantsHtml(post)).toBe(false)
  })
})

describe("renderErrorPage", () => {
  it("escapes the requested path — it is attacker-controlled text in a page", () => {
    const html = renderErrorPage(
      {
        method: "GET",
        url: '/<script>alert("x")</script>',
        headers: NAV,
      } as http.IncomingMessage,
      404,
      NO_BUILD,
    )
    expect(html).toContain("&lt;script&gt;")
    expect(html).not.toContain("<script>alert")
  })

  it("reports a plain dist/ build by its directory name when it has no stamp", () => {
    const root = mkdtempSync(join(tmpdir(), "unbien-plain-dist-"))
    try {
      mkdirSync(join(root, "dist"))
      writeFileSync(join(root, "dist/index.html"), "<title>x</title>")
      expect(servedBuild(join(root, "dist")).stamp).toBe("dist")
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })
})
