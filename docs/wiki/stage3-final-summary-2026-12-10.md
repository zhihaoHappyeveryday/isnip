# Stage 0 → Stage 3 Final Closure Ledger (2026-12-10)

**Date**: 2026-12-10  
**Final Code Commit**: `isnip-integrated@3863ace` (`refactor/first-principles-slim-perf`)  
**Fixed Baseline**: `isnip-integrated@ba740d6` (28,390 `Sources/` SLOC)  
**Host**: Apple M1 (`arm64`, 8 cores, 16 GiB RAM), macOS 27.0.1 (`26A434`), Swift 6.4.2.

## 1. Final Integrated Verification Gate (Directly Verified at `3863ace`)

Executed in isolated temporary `HOME`/`CFFIXED_USER_HOME`/`TMPDIR`/`XDG_*` under `caffeinate -di`:
- **Full `swift test -j 4`**: **512 tests executed — 490 passed, 22 opt-in/packaged skipped, 0 failures** (`AirSnipCoreTests`: 124 / 8 skipped / 0 failures; `AirSnipAppTests`: 388 / 14 skipped / 0 failures, including 21/21 `SettingsInteractionTests` at 2× display scale).
- **Release policy check (`scripts/test-release-policy.py`)**: **`release-policy: ok (iSnip v1.0.13, build 41)`**.
- **Packaged smoke & strict codesign (`scripts/test-app-smoke.sh`)**: **`smoke-test: ok (iSnip v1.0.13)`**, `codesign --verify --deep --strict` valid on disk & satisfies Designated Requirement, `PackagedSmokeTests` verified real bundled `pngquant`/`oxipng` & translation self-test; production `iSnip` Mach-O binary contains zero `SmokeTestRunner` or experimental flag symbols.
- **Worktree hygiene**: All temporary worktrees under `.worktrees/` and merged stage branches removed.

## 2. Code Size Trajectory (`Sources/` SLOC vs `ba740d6`)

| Milestone | Commit | `Sources/` SLOC | Δ vs `ba740d6` | `Tests/` SLOC | Key Driver |
| --- | --- | ---: | ---: | ---: | --- |
| **Stage 0 Baseline** | `ba740d6` | 28,390 | 0 | 17,391 | Fixed snapshot baseline |
| **Stage 1 Integrated** | `b455d71` | 27,398 | −992 (−3.5%) | 19,020 | Declarative settings (−848), table smoke (−395), longshot cleanup (−311) |
| **Stage 2 Integrated** | `2eba7fb` | 27,469 | −921 (−3.2%) | 19,033 | +71 SLOC for 50× hidden pins, 52× loupe, 51× streaming PNG |
| **Stage 2.5 Integrated** | `35cf038` | 29,254 | +864 (+3.0%) | 22,122 | Effective 3B/3C wins + ~1,000 SLOC unenabled experimental probes |
| **Stage 3 Final** | **`3863ace`** | **25,100** | **−3,290 (−11.6%)** | **23,524** | Moved `SmokeTestRunner` to `Tests/`, deleted 3 unenabled experiments & 4 legacy migrations (`AirSnipApp` −2,982, `AirSnipCore` −308) |

## 3. Effective Performance & Resource Gains (Default-On, Zero UX Degradation)

| Feature / Hotspot | Baseline (`ba740d6`) | Final (`3863ace`) | Improvement & Parity Proof |
| --- | ---: | ---: | --- |
| **Longshot `makeCGImage()` Memory** (`1200×15000`) | +68.75 MiB | **+16 KiB** | **~4,400×** reduction via streaming `CGDataProvider` |
| **5K Toolbar Hover Redraw** | 37.515 ms | **0.070 ms** | **~536×** speedup; 5-layer `CALayer`, other 4 layers 0 redraws |
| **Longshot `makeCGImage()` Time** | 33.496 ms | **0.078 ms** | **~430×** speedup |
| **5K Active Annotation Drag** | 37.515 ms | **0.270 ms** | **~139×** speedup; other 4 layers 0 redraws |
| **5K Pixel Magnifier Move** | 37.515 ms | **0.500 ms** | **~75×** speedup; 0 pixel diff across all frames, 0 redraws on other 4 layers |
| **20×4K Real Hidden Pin Windows** | 1,658.9 MiB | **29.8–35.6 MiB** (repeat 34–43 MiB) | **46.6×–55.8×** real-window drop via lossless spill + `1×1` transparent refresh (`NSWindow` preserved, WindowServer also dropped) |
| **Longshot Streaming PNG Peak** (`1200×15000`) | +70.17 MiB (199 ms ImageIO) | **+1.38 MiB (202 ms)** | **~51×** lower peak at parity speed, smaller file, 100% lossless |
| **Clipboard PNG Validation Peak** (9 MB) | ~11.4 MiB | **~1.0 MiB** | **~11.4×** peak drop |
| **Menu Capture Entry Delay** | 150 ms fixed sleep | **11–30 ms** | **5×–13.7×** faster, 0 fixed sleep |
| **Blur Core (`vImage`, radii 8/32/96)** | Old scalar blur | **4.63× / 7.05× / 11.77×** | Full strict bake P95 `72.2 → 22.2 ms` (**3.26×**), **0 pixel diff** inside & outside |
| **Longshot Auto-Scroll & Stitch** | 388.6 ms (28-step) | **207.6 ms** (1.87×) + SIMD **1.25–3.63×** sig / **1.03–1.45×** push | Verified across 3 random seeds (192 random + 93 extreme rects, `1–8191 px`, 0 diff) + 240 random ROI rects; ROI wake retained for probing while stitching waits for original stable-frame timing (earlier 4.5× early-stitch claim revoked at `fe4e787` to prevent unpainted placeholder rows) |
| **Pending `copy -> F3` Draft Memory** | 43.0 MiB | **13.0 MiB** | **~3.3×** reduction (−30 MiB) |
| **Sparse Long Image OCR** | 838–868 ms | **330–351 ms** | **2.4–2.6×** speedup (solid-tile skip + bounded parallel; startup warmup retained for 56–63 ms small image) |

## 4. Post-Beta Live-Rendering & Full Parity Audit (`21f5fac` & `fe4e787`)

Following real-device testing of `1.0.16-beta-1` and a full differential audit against `ba740d6` across all 26 modified source files:
- **`21f5fac` (Live `CALayer` double-flip fix)**: Removed 4 redundant `isGeometryFlipped = true` assignments in `LayeredOverlaySurface` (`CaptureOverlayController.swift`) so sublayers inherit `OverlayCanvasView.isFlipped == true` cleanly without XOR-inverting `root`, `backing`, `dim`, `committed`, or layer masks.
- **`fe4e787` (8 behavioral parity fixes + live-`CALayer` regression suite)**: Fixed color-picker quick-swatch dirty rect clipping adjacent toolbar icons, `hideAll` cancelling an open pin Save As panel, closing a pin after confirming Save As dropping completion toast/format persistence, OCR on pin B blocked while editing pin A, copying during F3 cold-read dropping the pending F3 pin, ROI early-stitch risking grey placeholder rows, settings search inheriting category disabled rules for compression options, and stale clipboard wording in quit-failure alerts. Also calibrated 1× drag-handle anti-aliasing threshold in `SettingsInteractionTests`.
- **Updated Final SLOC (`ef9f34e` + WindowServer fence fix)**: `Sources/` = **~25,121 SLOC** (**−3,269 / −11.5%** vs `ba740d6`); `Tests/` = **24,208 SLOC** (**+6,817**).
- **Post-fix Release Performance Re-Verification (`ef9f34e` + WindowServer sync fence)**: All 8 benchmark categories verified on Apple M1 (1× display): 5K hover **0.039–0.043 ms (866×–971×)**, drag **0.166–0.174 ms (215×–226×)**, magnifier **0.499–0.505 ms (75×)**; longshot `makeCGImage()` **+16 KiB (4,400×) / 0.069–0.087 ms (387×–488×)**; streaming PNG **153.9 ms (1.13× faster than ImageIO) / +0.844 MiB (83.2× lower peak)**; 28-step stitch **130.3–131.3 ms (2.97×)** + SIMD **1.28–3.47×**; vImage blur **4.55×–10.42×** core / **16.54 ms (3.21×)** strict bake (0 pixel diff); menu entry **10.69–19.10 ms**; 9 MB PNG validation **+0.969 MiB cold (11.7×) / +0.172 MiB warm (62.1×)**; F3 draft **42.38 → 12.42 MiB (3.41×)**; sparse long OCR **2.48×–2.52×**; and 20×4K hidden pins dropped from **776.75 → 26.31 MiB (29.5× on 1× display, beating `3863ace`'s 30.8 MiB)** while preserving 0-flash `animationBehavior = .none` reveal via a synchronous `CGWindowListCopyWindowInfo` WindowServer fence before `orderOut(nil)`.

## 5. Architecture Decisions & Preserved Invariants

- **Added**: [ADR 0005](../adr/0005-spill-cold-pins-and-drafts-to-disk.md) — Cold-state disk spill for hidden pins & pending F3 drafts + `1×1` transparent, click-through, non-activating backing refresh.
- **Preserved**: `ADR 0001`–`0004` (including `ADR 0004` single synchronous clipboard publication — deferred clipboard was empirically rejected due to slower cross-process first paste), `GLOSSARY.md` (zero implementation leakage), 100% pixel-identical custom UI, macOS 14+ (translation 15+), `arm64 + amd64` support, bundled `Vendor/` `oxipng`/`pngquant`, WebP `16,383 px` PNG fallback, and zero external SwiftPM dependencies.
