# Stage 1 Parallel Wave Plan (2026-12-10)

Designed on **2026-12-10** after locking the Stage 0 baseline at `isnip-integrated@ba740d6`. All implementation batches must follow **Implement Codebase Design**, match existing repository style, avoid over-defensive coding, and preserve 100% pixel-and-policy parity.

## Why Two Waves in Parallel Worktrees + Fresh Sessions

Splitting Stage 1 into two disjoint file-ownership waves lets 3 independent sessions run concurrently in Wave 1 and 2 in Wave 2 via separate `git worktree` checkouts branched off the Stage 0 closure commit. Fresh sessions read `docs/wiki/index.md` directly and stay focused on a narrow set of files without cross-module merge conflicts.

## Wave 1 — Three Disjoint Parallel Tracks

| Track | Scope | Primary File Ownership (`Sources/`) | Target Goals |
| --- | --- | --- | --- |
| **Batch 1A** | Declarative Settings, Design System & Config | `SettingsWindowView.swift`, `MagpieDesignSystem.swift`, `PaletteAndConfig.swift` (4,489 SLOC at `ba740d6`) | Single declarative schema driving 7 settings categories, cross-page search, menu/hotkey bindings; zero visual/behavior drift. |
| **Batch 1B** | Layered Dirty-Rect Canvas + Declarative Overlay UI | `CaptureOverlayController.swift`, `AnnotationRenderer.swift` (5,607 SLOC at `ba740d6`) | Split static frozen `CALayer` + mask + committed annotations + active dirty-rect layer (targeting A1 50x–130x redraw cut); unify toolbar/style/magnifier layout, draw & hit-testing; remove avoidable fixed waits/polls. |
| **Batch 1D** | Longshot Zero-Copy Crop, Streaming Export & Path Unification | `LongshotEngine.swift`, `LongshotOverlayController.swift`, `LongshotCaptureSource.swift`, `LongshotCrop.swift`, `LongshotMatchLane.swift`, `LongshotSavePNG.swift` (4,198 SLOC at `ba740d6`) | Eliminate redundant full-frame CPU RGBA copies, unify matching paths without breaking tests/smoke, remove +68.75 MiB duplicate export buffer peak via streaming export. |

**Wave 1 Integration Gate**: Merge 1A, 1B, 1D sequentially into `refactor/first-principles-slim-perf`, resolve any minor interface seams, and pass full XCTest + `scripts/test-app-smoke.sh` + `scripts/measure-baseline.py` before starting Wave 2.

## Wave 2 — Two Parallel Tracks (After Wave 1 Integration)

| Track | Scope | Primary File Ownership (`Sources/`) | Target Goals |
| --- | --- | --- | --- |
| **Batch 1C** | Cold-State Lossless Disk Spill for Hidden Pins & Pending F3 Draft | `PinWindowController.swift`, `AppMain.swift`, `ClosedPinHistory.swift`, `PinAnnotationState.swift` | Spill hidden-pin bitmaps and pending `copy -> F3` reversible draft to lossless temp disk files with fail-safe RAM fallback on write error; decode on demand (targeting A2 ~86x residency drop). |
| **Batch 1E** | Table-Driven Smoke Runner + Shared Codec/OCR/System Glue | `SmokeTestRunner.swift`, `ImageCodecs.swift`, `SystemServices.swift`, `OCRBubbleWindowController.swift`, `SelectionTranslationController.swift`, `PNGFileDelivery.swift`, `PNGFileValidation.swift` | Compress `SmokeTestRunner` in place via table-driven fixtures (preserving all `--smoke-test` entry points); consolidate shared encoding/validation/controller glue without altering publication timing (ADR 0004). |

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
