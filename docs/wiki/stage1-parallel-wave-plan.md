# Stage 1 Parallel Wave Plan (2026-12-10)

Designed on **2026-12-10** after locking the Stage 0 baseline at `isnip-integrated@ba740d6`. All implementation batches must follow **Implement Codebase Design**, match existing repository style, avoid over-defensive coding, and preserve 100% pixel-and-policy parity.

## Why Two Waves in Parallel Worktrees + Fresh Sessions

Splitting Stage 1 into two disjoint file-ownership waves lets 3 independent sessions run concurrently in Wave 1 and 2 in Wave 2 via separate `git worktree` checkouts branched off the Stage 0 closure commit. Fresh sessions read `docs/wiki/index.md` directly and stay focused on a narrow set of files without cross-module merge conflicts.

## Wave 1 — Three Disjoint Parallel Tracks

On **2026-12-10**, detailed specs and 16 tracer-bullet tickets were reviewed and approved by the user, published locally under `.scratch/wave1-1a-settings/` (4 tickets), `.scratch/wave1-1b-canvas/` (6 tickets), and `.scratch/wave1-1d-longshot/` (6 tickets), with zero overlapping `Sources/` files across the three Wave 1 tracks.

| Track | Scope | Primary File Ownership (`Sources/`) | Specs & Tickets | Target Goals (Estimated on 2026-12-10 vs `ba740d6`) |
| --- | --- | --- | --- | --- |
| **Batch 1A** | Declarative Settings, Design System & Config | `SettingsWindowView.swift`, `MagpieDesignSystem.swift`, `PaletteAndConfig.swift` (4,489 SLOC at `ba740d6`) | `.scratch/wave1-1a-settings/` (4 tickets) | Single declarative `SettingsCatalog` + strong-typed `SettingsRenderer` (zero `AnyView`), `HotkeyDescriptor` single-source table, static `MagpiePalette`; est. **-1,399 to -1,749 SLOC**; preserve `SettingsWindow` class name for 1D. |
| **Batch 1B** | Layered Dirty-Rect Canvas + Declarative Overlay UI | `CaptureOverlayController.swift`, `AnnotationRenderer.swift`, plus ~15-line menu gate in `AppMain.swift` (5,607 SLOC at `ba740d6`) | `.scratch/wave1-1b-canvas/` (6 tickets) | 5-layer `CALayer` + `CanvasDamage` (eliminating 82 full-view `needsDisplay = true`, targeting A1 45x–140x redraw speedup), `OverlayChromeEngine` pure layout/hit/diff, remove 150 ms menu sleep; est. **-1,827 to -2,447 SLOC**. |
| **Batch 1D** | Longshot Zero-Copy Crop, Streaming Export & Path Unification | `LongshotEngine.swift`, `LongshotOverlayController.swift`, `LongshotCaptureSource.swift`, `LongshotCrop.swift`, `LongshotMatchLane.swift`, `LongshotSavePNG.swift` (4,198 SLOC at `ba740d6`) | `.scratch/wave1-1d-longshot/` (6 tickets) | Internal `PixelView` zero-copy crop, `CanvasState` snapshot, dual `push` merge, streaming `LongshotOutput` (`CGDataProvider` direct callbacks eliminating +68.75 MiB export peak & 33.5 ms copy), opaque fast raster; est. **-992 to -1,380 SLOC**; preserve `LongshotCrop.accepts`/`pixels` for 1B. |

**Cross-Track Contract Checks Verified on 2026-12-10 (at `isnip-integrated@afea1ec`)**:
- 1A does not touch `AppMain.swift` or `CaptureOverlayController.swift`, and preserves `SettingsWindow` (`window is SettingsWindow` used by 1D) plus all `AirSnipConfig`/`ToolbarConfig`/`Magpie*` symbols.
- 1B restricts `AppMain.swift` edits to the ~15-line menu capture gate (isolated from Wave 2 1C) and preserves all `PinWindowController` & `SmokeTestRunner` seams.
- 1D touches only the 6 `Longshot*.swift` files and preserves `LongshotCrop.accepts`/`pixels` (called by 1B) and `LongshotSavePNG` / `LongshotSessionController` entry points.

**Wave 1 Integration Gate (Completed on 2026-12-10 at `isnip-integrated@e225c4f`)**: Merged 1A (`0da3317`), 1D (`fbe85cd`), and 1B (`5b81e61`) sequentially with zero conflicts. Integrated `swift test -j 4` passed **465/465** (6 opt-in skipped, 0 failures), `scripts/test-app-smoke.sh` passed **7/7**, and `codesign --verify --deep --strict` passed. See [wave1-integrated-results-2026-12-10.md](wave1-integrated-results-2026-12-10.md) for exact SLOC (`27,442`, `-948`) and Tier A benchmark results.

## Wave 2 — Two Parallel Tracks (Approved on 2026-12-10 at `isnip-integrated@6ed16bd`)

On **2026-12-10**, detailed Wave 2 specs and 12 tickets were reviewed and approved by the user, published locally under `.scratch/wave2-1c-pins/` (5 tickets) and `.scratch/wave2-1e-smoke-services/` (7 tickets), with zero overlapping files across both `Sources/` and `Tests/`.

| Track | Scope | Primary File Ownership (`Sources/`) | Specs & Tickets | Target Goals (Estimated on 2026-12-10 vs `6ed16bd`) |
| --- | --- | --- | --- | --- |
| **Batch 1C** | Cold-State Lossless Disk Spill for Hidden Pins & Pending F3 Draft + Startup/Menu Cleanup | `PinWindowController.swift`, `AppMain.swift` (preserving 1B zero-150ms menu gate), `ClosedPinHistory.swift`, `PinAnnotationState.swift` | `.scratch/wave2-1c-pins/` (5 tickets) | Shared cold-state temp file module for hidden pins (`hideAll`) and pending `copy -> F3` draft with fail-safe RAM fallback, preserving same window/scroll/undo state & ADR 0002 #05; retain startup Vision OCR warmup per user decision; est. **+255 to -55 SLOC**; candidate for ADR 0005 in Stage 3. |
| **Batch 1E** | Table-Driven Smoke Runner + Shared Codec/OCR/System Glue | `SmokeTestRunner.swift`, `ImageCodecs.swift`, `SystemServices.swift`, `OCRBubbleWindowController.swift`, `SelectionTranslationController.swift`, `OCREngine.swift`, `PNGFileDelivery.swift`, `PNGFileValidation.swift` | `.scratch/wave2-1e-smoke-services/` (7 tickets) | In-place table-driven compression of `SmokeTestRunner` (-550 to -830 SLOC) preserving 7/7 smoke, 23 pin scenarios, standalone CLIs, and all 22+ previews; share PNG codec/validation mechanisms without mixing ADR 0004 clipboard timing; empirically replace 75 ms save-panel poll only if zero-regression proven; est. **-751 to -1,243 SLOC**. |

**Wave 2 Integration Gate (Completed on 2026-12-10 at `isnip-integrated@b455d71`)**: Merged 1C (`f873ea3`) and 1E (`7b702ac`) sequentially with zero conflicts. Full Stage 1 integrated `swift test -j 4` passed **479/479** (8 opt-in skipped, 0 failures), `scripts/test-app-smoke.sh` passed **7/7**, and `codesign --verify --deep --strict` passed. See [wave2-integrated-results-2026-12-10.md](wave2-integrated-results-2026-12-10.md).

## Per-Batch Verification Gate

Every batch must pass before merging back into `refactor/first-principles-slim-perf`:
1. `python3 scripts/measure-baseline.py` — record exact net `Sources/` SLOC delta.
2. Full `swift test` (plus targeted rerun documentation if any pre-existing focus/timing flake occurs).
3. Isolated `scripts/test-app-smoke.sh` (7/7 passing) and `codesign --verify --deep --strict`.
4. Relevant `ISNIP_RUN_BASELINE_BENCH=1` benchmark comparison against Stage 0 numbers in [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md).

## Stage 2 & Stage 3 Follow-Up

- **Stage 2**: Re-run full SLOC + A1–A4 + idle footprint benchmarks on the integrated branch; report any remaining SLOC gap vs `<= 14,194` or hotspot gap to the user before further compression or single-module Worker evaluation.
- **Stage 3**: Draft qualifying ADRs (e.g., cold-state disk spilling) and archive final metrics into `docs/wiki/`.

## Related Pages

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md)
- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md)
- [user-preferences.md](user-preferences.md)
