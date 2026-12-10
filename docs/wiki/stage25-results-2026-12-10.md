# Stage 2.5 Integrated Results (3A + 3B + 3C)

**Date**: 2026-12-10  
**Integrated Code Commit**: `isnip-integrated@35cf038` (`refactor/first-principles-slim-perf`)  
**Policy Anchor**: Decision #8a (performance & resource reduction beat SLOC) and Decision #10b (zero UX degradation across all remaining 9 feature areas).

## 1. Integrated Verification Gate (Directly Verified at `35cf038`)

- **SLOC (`scripts/measure-baseline.py --baseline-ref ba740d6`)**:
  - `Sources/`: **29,254 SLOC** (vs `ba740d6` 28,390: **+864**, +3.0%; `AirSnipCore` **−145**, `AirSnipApp` **+1,009**).
  - `Tests/`: **22,122 SLOC** (vs `ba740d6` 17,391: **+4,731**, including randomized-rect Longshot, blur, loupe, residency, and cross-process clipboard suites).
- **Unit & UI Test Suite (`swift test -j 4`, isolated `HOME`/`TMPDIR`/`XDG`, `caffeinate -di`)**:
  - `AirSnipCoreTests`: **124 executed (116 passed, 8 opt-in skipped, 0 failures)**.
  - `AirSnipAppTests`: **416 executed (402 passed, 13 opt-in/unprivileged skipped, 1 pre-existing environment-scale failure)** — `SettingsInteractionTests.testToolbarOrderHandlesEmptyHiddenCardAndOneOrNoToolbarItems:373` (`hasDragHandle` bitmap contrast `> 0.14`) failed only because the display switched to `1920×1080 @ 1.0×` non-Retina (`NSScreen.screens` verified at `1.0`); `SettingsWindowView.swift`, `MagpieDesignSystem.swift`, and `SettingsInteractionTests.swift` have 0 diff since Wave 1 (`e225c4f`) and passed 21/21 at `2.0×` on `64ef520`.
- **Packaged App Smoke & Strict Codesign (`scripts/test-app-smoke.sh`)**:
  - **`smoke-test: ok (iSnip v1.0.13)`** — all 7/7 smoke stages, strict codesign, bundled `oxipng`/`pngquant`, and all pin history/recovery/text-pin assertions passed cleanly.

## 2. Empirical Results & Zero-UX-Degradation Gate Decisions (Reported by Codex Tracks, Zero-Overlap Audited)

### Track 3A — Pin Residency & Reveal (`919fdf2` + `9c84cd9`, `.scratch/wave3-3a-pins/05-adr-facts.md`)
- **Shrunken active-pin spill (`3A-01 / 3A-02 / 3A-05`)**: Shrinking 20×4K real windows to `1/25` area cut steady-state physical memory from **1,364 → ~70–100 MiB (~13.6×–19.5×)**, with first zoom transition frame in **4.95 ms** (down from 15.78 ms) and cold `⌘C` lease handoff in **2.46 / 3.15 ms** (P50/P95) without decoding PNG on keystroke. However, full-res re-sharpen took **83–94 ms P50 / 98–142 ms P95**, exceeding the 40–66 ms UX bar. **Decision**: keep opt-in (`ISNIP_PIN_ACTIVE_SPILL=1`), do **not** enable by default.
- **Hidden pins (`ADR 0005` ready)**: 3-round real 20×4K hide/reveal cold steady-state held at **34.41 / 37.94 / 42.81 MiB** (40×–55× below ~1,659 MiB hot state) while preserving `NSWindow` identity and lossless original/draft fidelity.
- **4-way parallel batch reveal (`3A-03`)**: Faster first window (`96 → 73 ms`), but full batch regressed (`2.14 → 3.50 s`) with higher peak (`1,719 MiB`). **Decision**: keep serial default.
- **Idle heap pressure relief (`3A-04`)**: `malloc_zone_pressure_relief` returned **0 B** across 6 default/all-zone trials. **Decision**: do not call in production.

### Track 3B — Loupe, Blur & Frozen Capture (`305a69f`)
- **Loupe direct grid + glyph reuse (`3B-01`)**: 5K draw mean dropped **0.711 → 0.500 ms** (**75× faster** than Stage 0's 37.515 ms; 1.42× over Stage 2), **0 pixel diff** across 64×3 loupe frames + 5 PNG previews + 32 CALayer frames, **0 redraws** on the other 4 layers (enabled strictly on aligned 2× opaque sRGB; exact Quartz fallback elsewhere).
- **Bounded vImage blur (`3B-02`)**: 256² kernel P50 sped up **4.63× / 7.05× / 11.77×** at radii 8 / 32 / 96; strict full-image blur bake P95 dropped **72.19 → 22.15 ms (3.26×)** with **0 pixel diff** inside and outside blur regions (beating the ±1/255 allowance), within 16 MiB LRU / 32 MiB local budget, fail-closed on strict error.
- **Frozen preview zero-copy probe (`3B-03`, wired in `3C-07`)**: Synthetic sRGB/P3/ICC/HEX fixtures had 0 diff and 8/8 IOSurface release after last reader; because this host has a single 2× SDR display and isolated tests hold no Screen Recording TCC grant, native zero-copy stayed unqualified and falls back safely to `captureImage`.
- **Copy preparation audit (`3B-04`)**: Uncovered true non-encoding floor (plain crop `< 0.7 ms`, overlay dismiss `4.9–7.3 ms`, complex strict blur `18.9 ms`), wired `observeCopyStep` for honest end-to-end accounting.

### Track 3C — Deferred Clipboard, Longshot & OCR (`3cd3291` + `47e848f` + `cbad920`, `.scratch/wave3-3c-clipboard-longshot-ocr/08-adr-facts.md`)
- **Deferred clipboard (`3C-01 / 3C-02 / 3C-03 / 3C-08`)**: Single-version promised PNG, F3 direct borrow (12–19 ms), clean-quit same-item materialization (`changeCount + 1`), and single-encode shared longshot save/clipboard source all passed. However, external cross-process first-paste latency regressed from **0.43–1.33 ms → 5.92–23.16 ms** (with one empty 2× read) and full keystroke P95 stayed at **32.97–104.61 ms**. **Decision**: keep **ADR 0004** active by default; do **not** supersede it with ADR 0006; retain `ISNIP_CLIPBOARD_DELIVERY=promised` as an opt-in experiment only. File export keeps bundled `pngquant + oxipng`.
- **Longshot SIMD matching (`3C-04` + randomized-rect regression `47e848f`)**: Verified across 3 random seeds (`3c0405decafe1234`, `43014e2e87d83550`, `a4c6fc204a34b326`), **192 random stitch rects + 93 extreme widths/strides** (`1–8191 px` kernel bounds, `26–6393 px` crop widths) with **0 pixel/step diff**. Caught and fixed narrow-box (`48 px` / `89 px`) SIMD slowdown so sub-vector buckets run scalar (`~1.00×`), while SIMD-eligible widths achieved **1.25–3.63×** row-signature speedup and **1.03–1.45×** full `push` speedup.
- **Longshot session-scoped ROI wake (`3C-05`)**: Scripted scroll-to-first-valid-result P95 dropped **102.6 → 22.5 ms (4.5×)**; 240 randomized ROI geometry rects verified clean stream config / single-frame fallback and teardown (live physical `SCStream` remains gated on Screen Recording TCC).
- **Bounded parallel OCR + exact solid-color tile skip (`3C-06`)**: Sparse long image skipped 12/17 solid tiles, cutting P50 **838–868 → 330–351 ms (2.4–2.6×)**; dense page **1.63–1.65 → 1.56–1.59 s**; exact parity on text, paragraphs, barcodes, and cancellation; startup OCR warmup retained (56–63 ms small image).

## 3. Ready for Stage 3 Formal Closure

1. Remove `.worktrees/s25-sw2-3a` and `.worktrees/s25-sw2-3c` plus merged branches `refactor/s25-sw2-3a` and `refactor/s25-sw2-3c`.
2. Draft & commit `docs/adr/0005-spill-cold-pins-and-drafts-to-disk.md` (documenting hidden-pin & pending-F3 cold spill + `1×1` transparent refresh backing release; keeping `docs/adr/0004-clipboard-image-publication.md` active and un-superseded).
3. Publish final Stage 0 → Stage 3 executive ledger in `docs/wiki/` and optionally package a local `arm64` Release `.app` if requested.
