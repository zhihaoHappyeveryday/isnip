# Stage 2.5 Parallel Execution Plan (3A / 3B / 3C)

**Date**: 2026-12-10  
**Base Commit**: `isnip-integrated@e05c053` (`refactor/first-principles-slim-perf`)  
**Policy Anchor**: Decision #8a (performance & resource reduction beat SLOC when in conflict) and Decision #10b (zero UX degradation across all remaining 9 feature areas) in [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md).

## 1. Approved Scope & Zero-Overlap Territories

Three zero-overlap tracks cover all 6 remaining high-leverage optimizations (18 tickets total; untracked specs & tickets live in `.scratch/wave3-{3a-pins,3b-canvas-blur-capture,3c-clipboard-longshot-ocr}/`):

| Track | Branch / Worktree | Exclusive `Sources/` Ownership | Exclusive `Tests/` Ownership |
|---|---|---|---|
| **3A — Pin Residency & Reveal** | `refactor/s25-3a` (`.worktrees/s25-3a`) | `PinWindowController.swift`, `PinAnnotationState.swift` | `PinDisplayTests.swift`, `PinVisibilityTests.swift`, `ReversiblePinAnnotationTests.swift`, `PinHistoryPerformanceTests.swift` |
| **3B — Loupe, Blur & Frozen Capture** | `refactor/s25-3b` (`.worktrees/s25-3b`) | `CaptureOverlayController.swift`, `FirstCapture.swift`, `+FrozenPreviewFrame.swift`, `ImageCodecs.swift`, `BlurPreview.swift`, `AnnotationRenderer.swift` | `CaptureCursorTests.swift`, `OverlayChromeEngineTests.swift`, `+FrozenPreviewFrameTests.swift`, `BlurResourceTests.swift` |
| **3C — Deferred Clipboard, Longshot & OCR** | `refactor/s25-3c` (`.worktrees/s25-3c`) | `AppMain.swift`, `SystemServices.swift`, `+DeferredClipboard.swift`, `LongshotCaptureSource.swift`, `LongshotOverlayController.swift`, `LongshotSavePNG.swift`, `SmokeTestRunner.swift`, `LongshotEngine.swift`, `OCREngine.swift`, `+StreamingPNG.swift` | `ClipboardActionTests.swift`, `ClipboardHandoffTests.swift`, `ClipboardPublicationTests.swift`, `IrregularLongshotTests.swift`, `LongshotLifecycleTests.swift`, `LongshotSnapshotTests.swift`, `LocalVisionOCRTests.swift` |

Cross-track interfaces are strictly one-way, never co-edited:
- 3B delivers `FrozenPreviewFrame` reader → 3C wires a single hook in `SystemServices.displayReaders` (`C07`).
- 3C delivers `DeferredClipboard` hot/cold lease interface → 3A consumes it for cold pin `⌘C` (`A02`).
- 3B audits copy-preparation timing (`B04`) → 3C measures end-to-end keystroke-to-return across all entrypoints (`C03`).

## 2. Two-Subwave Parallel Execution Strategy

To eliminate speculative interface mocks while maximizing 3-way parallelism:

- **Subwave 1 (3-Way Parallel Core — 12 of 18 tickets, zero cross-track blockers)**:
  - **3A**: `3A-01` (shrunken pin `≤ 1/4` area + 2.5s idle lossless spill), `3A-03` (4-way memory-budgeted batch reveal preserving Z-order), `3A-04` (repeat-round idle heap pressure relief comparison).
  - **3B**: `3B-01` (loupe direct pixel buffer + glyph reuse, 5K `< 0.35 ms` / `> 100×`, 0 pixel diff), `3B-02` (bounded vImage/Metal blur 10–100×, `±1/255` blur-only tolerance, fail-closed), `3B-03` (frozen capture zero-copy qualification probe: HDR/ICC/multi-display/HEX 0-diff + `IOSurface` lifetime), `3B-04` (copy-preparation cost audit from real keystroke).
  - **3C**: `3C-01` (single-version `NSPasteboardItemDataProvider` + dual-level lossless streaming PNG), `3C-02` (F3 direct borrow + clean-quit same-item materialization), `3C-04` (SIMD longshot matching 3–5×, 0-diff), `3C-05` (session-scoped ROI `SCStream` frame trigger with single-frame fallback), `3C-06` (exact solid-color tile skip + bounded parallel OCR 2–8×, keeping startup warmup).
  - Merge all three Subwave 1 branches (`--no-ff`) into `refactor/first-principles-slim-perf` and verify compilation + tests.

- **Subwave 2 (Cross-Track Wiring & End-to-End Real-Device Gates — 6 remaining tickets)**:
  - **3A**: `3A-02` (wire cold-pin `⌘C` lease to 3C + original-image save/OCR/edit), `3A-05` (real-window multi-round memory, F3, quit joint gate + ADR 0005 evidence).
  - **3B**: `3B-05` (formal entry-point gate deciding fast-path adoption vs fallback after `3C-07` lands).
  - **3C**: `3C-07` (single-point wiring of `FrozenPreviewFrame` in `SystemServices`), `3C-03` (end-to-end `< 2 ms` P95 copy entrypoints + safe shared save), `3C-08` (end-to-end real-device gate + ADR 0006 evidence).
  - Final integrated gate on `refactor/first-principles-slim-perf`: `swift test`, `scripts/test-app-smoke.sh` (7/7), `codesign --verify --deep --strict`, all wrapped in `caffeinate -di` with isolated `HOME`/`TMPDIR`/`XDG`.

## 3. Hard Guardrails

- Coding methodology: `Implement Codebase Design (沿用项目编码风格, 避免过度防御性编码)`.
- Zero UX degradation: any fast path that fails its own pixel/memory/UX gate falls back to the proven path rather than trading quality for benchmark numbers.
- No external SwiftPM dependencies; preserve macOS 14+ (translation 15+), `arm64 + amd64`, startup Vision OCR warmup, and bundled `oxipng`/`pngquant` for file export.
- Formal `ADR 0005` (cold-state residency & `1×1` backing release) and `ADR 0006` (deferred single-version clipboard publication superseding `ADR 0004`) are written in Stage 3 only after real-device evidence passes.
