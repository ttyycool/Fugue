# Program glyph resource provenance

The glyph artwork was exported from the locally installed third-party reference app 0.1.0,
build 1853, SuperBlockIcons_SuperBlockIcons.bundle/Contents/Resources/Assets.car.
`provenance.json` records the source archive, catalog and exported file hashes.
The export entry point is `scripts/generate-program-glyphs.swift`; the source
catalog and JSON Schema live in `scripts/data/reference-program-glyphs*`.

The artwork and represented marks belong to their respective owners. This
provenance record does not grant a license or assign ownership to Fugue.

The base catalog contains 153 block glyphs from build 1853.
- 151 use vector PDF.
- Python and Node use transparent 256-pixel PNG exports of the native vector
  representation, because AppKit's PDF export drops their facet shading.

The catalog's aliases, display names and tile colours come from the same build.
- **Method:** each name was run as its own process in a reference session, and the
  sidebar row was captured at 2x in light appearance.
- **Aliases and names:** a name is an alias only if the reference app showed that program's
  tile for it. The display name is the displayed title.
- **Tile colours:** each tile's top and bottom colours and its glyph colour were
  sampled from that row.
- **Gradient glyphs:** Gemini and Antigravity are painted with layered linear
  gradients that approximate the original multi-colour fills.
- **Not run:** Tailscale, because the machine's app blocker stops that name. It
  keeps the terminal tile. Cloudflare was sampled through its `wrangler` alias.
- **Approximations:** Homey's rainbow background is approximated by two stops.
  Dark-appearance tiles reuse the light colours.

The tile's rim and shadow are drawn by Fugue. The glyph box (12 × 10 pt on the
24 pt tile canvas) was measured against build 1853.

## Fugue additions

`fugue-catalog.json` holds the programs Fugue recognises beyond the base catalog. The base
`catalog.json` contains only the selected program entries.
- `agy` (Antigravity CLI's command) maps to the existing Antigravity glyph.
- `traex`, `trae-cli` and `trae-agent` use `trae.pdf`. It is the TRAE mark: a 24-unit
  SVG path, also published by lobehub/icons. `scripts/generate-fugue-program-glyphs.swift`
  draws it into a PDF. The tile uses TRAE's brand green `#32F08C` on black.
