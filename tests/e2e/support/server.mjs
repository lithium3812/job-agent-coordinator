// Minimal static server for the UI tests: serves web/ on 127.0.0.1 only.
// web/config.js is never served (it holds real keys on a developer's
// machine); the tests answer config.js themselves (fixtures.mjs).

import { createServer } from "node:http";
import { readFile } from "node:fs/promises";
import { extname, join, normalize, sep } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = fileURLToPath(new URL("../../../web/", import.meta.url));
const PORT = Number(process.env.PORT || 4173);
const TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json",
};

createServer(async (req, res) => {
  let path;
  try {
    path = decodeURIComponent(new URL(req.url, "http://localhost").pathname);
  } catch {
    res.writeHead(400).end();
    return;
  }
  const rel = normalize(path === "/" ? "index.html" : path.replace(/^\/+/, ""));
  const file = join(ROOT, rel);
  // Case-insensitive: macOS file systems would serve Config.js as config.js.
  if (!file.startsWith(ROOT) || rel.split(sep).includes("..") || rel.toLowerCase() === "config.js") {
    res.writeHead(404).end();
    return;
  }
  try {
    const body = await readFile(file);
    res.writeHead(200, { "Content-Type": TYPES[extname(file)] || "application/octet-stream", "Cache-Control": "no-store" });
    res.end(req.method === "HEAD" ? undefined : body);
  } catch {
    res.writeHead(404).end();
  }
}).listen(PORT, "127.0.0.1", () => {
  console.log(`serving web/ at http://127.0.0.1:${PORT}/`);
});
