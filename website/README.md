# wormdb.dev

The public site for WormDB. Plain static files, zero build step, zero external
requests — fonts are self-hosted in `assets/fonts/`.

## Design: "sealed records"

The site is a dark engineering console built around the project's tagline,
"the key-value engine that keeps its receipts":

- **Palette**: near-black ink (`--bg #0A0C10`) with one seal color, amber
  `#F0B429`, for WORM marks and calls to action. Green means verified or OK,
  red means a rejected write, and cyan, violet, and green tell hashes apart in
  the chain. Every color is a CSS custom property at the top of `index.html`.
- **Themes**: dark is the house style. A light theme follows
  `prefers-color-scheme`, and the nav toggle overrides it, persisted as
  `wormdb-theme` (`light` or `dark`) in `localStorage`. Code panels stay dark
  in both themes.
- **Type**: IBM Plex Sans for text and IBM Plex Mono for code, labels, and
  data. Latin subsets, self-hosted.
- **Logo**: three stacked records on a rounded tile, the top one sealed in
  amber. `favicon.svg` and the `#i-logo` sprite symbol are the same drawing.
- **Hero**: the real engine, live. `engine/wormdb_ffi.wasm` (the
  `zig build wasm` module) runs an in-memory append log in the visitor's tab,
  and a canvas draws it as a worm: each segment is a write-once record that
  names the hash of the one before it, and the head is the newest. Visitors
  seal records, try a rewrite (the engine refuses it), flip a bit, verify the
  chain, and seal 10,000 records to see throughput measured in their own tab.
  A WormWire rail beside it shows the byte-exact frames the same calls would
  send to a server, and a pub/sub panel shows which `SUB` prefixes the event
  reaches. The browser build has no event bus, so that fan-out is drawn, not
  run, and the page says so. Without JavaScript the hero is a static SVG
  picture of the same log. Under `prefers-reduced-motion` records land without
  animation. At 721-980 px, a compact view beside the introduction mirrors
  the same live canvas and links to the full controls; it does not boot a
  second engine. The initial records wait until either view is at least 35%
  visible in an active tab for 250 ms, so an initial anchor scroll does not
  consume the introduction. Drawing pauses when both views are off screen.
- **WormWire band**: an annotated 116-byte `EVENT` frame (5-byte header,
  then channel and message) with a parse sweep that runs only while the band
  is on screen and motion is allowed, followed by four sourced facts: one
  connection, prefix + filter subscriptions, the 16 MiB / 16 KiB pre-auth
  frame caps, and the 4.8× (4.4× with auth) WormWire-vs-REST result from
  `docs/architecture/benchmarks.md`.
- **Features** are a numbered ledger, not icon cards, with pub/sub first.
- **Vectors** are shown as a data path: a durable raw vector beside its
  serving index, then the local query's HNSW, quantized, or exact route.
  The section also calls out metadata filtering, Linux peer fan-out, and
  directs readers to the benchmark harness instead of promising fixed speeds.
- **Sections** speak to two readers: "Use it" for application teams (clients,
  CLI, use cases) and "Build on it" for engine developers (procedures, domain
  packages, C FFI, Swift, WebAssembly). Proofs, vectors, clustering,
  platforms, quick start, and current boundaries follow.
- **Code tabs** are progressive enhancement: without JavaScript every panel is
  shown with its own title, so content and links stay usable.

## Files

- `index.html`: the page, with inline CSS, inline JS, and an SVG sprite.
- `engine/live.js`: loads the wasm module and wraps the C FFI (`append_log`,
  `append_log_verify`, `set`, `delete`, proof bundles). The store is opened
  with persistence `none`, so it lives in the tab's memory only.
- `engine/wire.js`: encodes WormWire frames exactly as
  `src/protocol/wire.zig` does.
- `engine/hero.js`: the worm, the frame rail, the pub/sub panel, and the
  controls.
- `engine/wormdb_ffi.wasm` and `engine/wasi-shim.mjs`: copies of the build
  output and of `scripts/wasi-shim.mjs`. Both are committed because Pages
  deploys this directory as is.
- `og.html` / `og.png`: the share image source and its rendered output.

## Editing

`og.html` is the source for `og.png` (1200×630). After editing it, serve this
directory over HTTP so the fonts load, render the page at a 1200×630 viewport,
and replace `og.png`. For example, with Chrome:

```bash
python3 -m http.server 8000 --directory website   # in one terminal
chrome --headless=new --hide-scrollbars --window-size=1200,630 \
  --screenshot=website/og.png http://127.0.0.1:8000/og.html
```

The hero needs the page served over HTTP too, since browsers do not load wasm
modules from `file://`. When changing `engine/hero.js`, bump its script URL's
`v` query in `index.html` so cached renderers cannot lag behind the markup.
When the FFI changes, refresh the module and shim from
the repository root:

```bash
zig build wasm -Dtarget=wasm32-wasi -Doptimize=ReleaseSmall --prefix /tmp/wdb-wasm-out
cp /tmp/wdb-wasm-out/bin/wormdb_ffi.wasm website/engine/
cp scripts/wasi-shim.mjs website/engine/
```

Keep the positioning and localhost quick start aligned with the root README.
The navigation and footer link to Meshrooms. Link benchmark source and measured
results with their conditions; avoid fixed performance or binary-size claims
without evidence for the published build. Numbers the hero measures are
labelled as measured in the visitor's tab, on their machine. If you change
`wire.js` or the hero's first record, update the band's hard-coded `EVENT`
frame and its byte counts to match.

After edits, check both themes at desktop and mobile widths, reduced motion,
section links, copy buttons, the hero controls, and the share image. Content
and links should remain usable without JavaScript. The site has no build step.

## Deploy

`.github/workflows/deploy.yml` publishes this directory to GitHub Pages on
every push to `main` that touches `website/`. `CNAME` pins the custom domain
`wormdb.dev` — DNS must point there (A/ALIAS to GitHub Pages, or CNAME
`igorls.github.io` for the apex via your DNS provider's flattening).
