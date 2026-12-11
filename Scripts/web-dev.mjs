#!/usr/bin/env node
// Local loop for the browser client: serves web-client/dist-site on this computer only, with the
// UI and host files read from their sources, so a change to them needs a reload and nothing else.
// A change to the engine needs web-client/build.sh again.
//
//   web-client/build.sh && node Scripts/web-dev.mjs [port]
//
// The page is the one the web site serves, content policy included (HTTPS and WSS only), so a
// relay is reached here exactly as it is there. The one addition is the engine's log in the
// page's console, and no push registration (a test build must not reach the push worker).
import { createServer } from "node:http";
import { readFile, readdir, stat } from "node:fs/promises";
import { extname, join, normalize, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(fileURLToPath(new URL("..", import.meta.url)));
const site = join(root, "web-client", "dist-site");
const sources = [join(root, "desktop", "ui"), join(root, "web-client")];
// Only these come from source; everything else (the wasm above all) is what build.sh made.
const live = new Set(["app.js", "strings.js", "klipy.js", "styles.css", "responsive.css", "web-host.js", "storage.js", "imgworker.js", "emoji-data.js", "third-party-notices.js"]);
const types = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
  ".wasm": "application/wasm", ".json": "application/json", ".png": "image/png", ".svg": "image/svg+xml",
};
const harness = "window.__HAVEN_HARNESS__ = { log: \"info\", pushOff: true };\n";

const isFile = (p) => stat(p).then((s) => s.isFile(), () => false);

async function fileFor(path) {
  const build = /^r\/[0-9a-f]+\/(.+)$/.exec(path);
  if (build && live.has(build[1])) {
    for (const dir of sources) if (await isFile(join(dir, build[1]))) return join(dir, build[1]);
  }
  const p = normalize(join(site, path));
  return p.startsWith(site + sep) && (await isFile(p)) ? p : null;
}

const port = Number(process.argv[2] || 4655);
await readdir(site).catch(() => {
  console.error("web-client/dist-site is missing: run web-client/build.sh first");
  process.exit(1);
});
createServer(async (req, res) => {
  const path = decodeURIComponent(new URL(req.url, "http://x").pathname).slice(1) || "index.html";
  const send = (status, type, body) => {
    res.writeHead(status, { "Content-Type": type, "Cache-Control": "no-store" });
    res.end(body);
  };
  try {
    if (path === "dev-harness.js") return send(200, types[".js"], harness);
    const file = await fileFor(path);
    if (!file) return send(404, "text/plain", "not found");
    let body = await readFile(file);
    if (path === "index.html") {
      const html = body.toString("utf8");
      const out = html.replace(/<script src="r\/[0-9a-f]+\/web-host\.js">/, (tag) => `<script src="dev-harness.js"></script>\n    ${tag}`);
      if (out === html) return send(500, "text/plain", "index.html: host script not found");
      body = out;
    }
    send(200, types[extname(file)] || "application/octet-stream", body);
  } catch (e) {
    console.error(e);
    send(500, "text/plain", "internal error (see the dev server log)");
  }
}).listen(port, "127.0.0.1", () => console.log(`browser client: http://localhost:${port}/`));
