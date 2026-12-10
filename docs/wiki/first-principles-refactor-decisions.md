# First-Principles Refactor Decisions (2026-12-10)

On 2026-12-10, following a 3-round `grill-with-docs` interview grounded in a read-only audit of `isnip-integrated@7f4cd74` plus the uncommitted working tree snapshotted at `isnip-integrated@ba740d6`, the user approved the following 14 architectural boundaries.

## Code Reduction Scope & Fidelity

1. **Snapshot baseline (2026-12-10)**: Refactoring starts from `refactor/first-principles-slim-perf` at `isnip-integrated@ba740d6` (28,390 `Sources/` SLOC, 448 XCTest methods in working tree before Stage 0 benchmarks).
2. **SLOC denominator (2026-12-10)**: ">50% code reduction" is measured strictly as net `Sources/` SLOC reduction against `isnip-integrated@ba740d6`, targeting **`<= 14,194` SLOC** (net deletion of at least 14,196 SLOC). Moving code to other directories/targets ("accounting transfers"), line-compression golf, and weakening test coverage are prohibited.
3. **Pixel-and-policy parity (2026-12-10)**: All custom hand-drawn UI appearance, interaction details, 9 user-facing feature areas, `GLOSSARY.md` semantics, 4 existing ADRs (`0001`–`0004`), and Batch 1–4 safety/recovery invariants must be preserved verbatim.
4. **Platform & packaging invariants (2026-12-10)**: Minimum macOS 14+ (macOS 15+ for translation), dual-architecture (`arm64` + `amd64`) packaging, bundled `Vendor/` `oxipng`/`pngquant` compression tools, and ADR 0004 single-publication clipboard semantics remain unchanged.
5. **Code-cutting levers & readability floor (2026-12-10)**: Zero external SwiftPM dependency transfers. Primary levers are declarative/table-driven engines, deep module unification, and in-place deduplication of `SmokeTestRunner.swift`. If clean, readable engineering reaches a hard floor short of 50.1%, work pauses to report the exact gap for user arbitration rather than sacrificing readability.
6. **`SmokeTestRunner.swift` policy (2026-12-10)**: As of `isnip-integrated@ba740d6`, `Sources/AirSnipApp/SmokeTestRunner.swift` accounted for 3,264 SLOC (11.5% of `Sources/`). It stays in place with all `--smoke-test` / self-test packaging entry points intact, compressed genuinely via table-driven scenarios and shared fixtures.

## Performance & Resource Strategy

7. **Dual-tier acceptance criteria (2026-12-10)**:
   - **Tier A (10x–100x measurable targets on controllable waste)**: localized canvas redraw pixel workload/CPU, hidden-pin and idle-draft `phys_footprint`, longshot redundant CPU frame copies & double-buffer export peaks, and avoidable fixed sleeps/polling.
   - **Tier B (physical/OS floor)**: cold launch, ScreenCaptureKit first frame, longshot target-app scrolling, warm Vision OCR, and `.app` bundle size — measured empirically first, minimizing avoidable app overhead without claiming physically impossible literal 100x reductions.
8. **Conflict arbitration (2026-12-10)**: Prioritize win-win architectural simplifications (both fewer lines and lower CPU/memory). When code reduction and optimization conflict, code simplicity wins by default; exceptions are allowed only for the top 1–2 empirically measured hotspots.
9. **Process architecture (2026-12-10)**: Remain single-process with aggressive lazy loading and post-use unloading. Only if real-machine measurements later prove unfreeable OS framework dirty pages block idle footprint goals will a single-module on-demand XPC worker be evaluated.
10. **Cold-state memory spilling (2026-12-10)**: Hidden pins (`orderOut`) and the pending `copy -> F3` reversible annotation draft may spill lossless PNG payloads to temporary disk files and release decoded RAM bitmaps, decoding on demand upon reveal/F3. Disk-write failures must fall back safely to retaining the payload in RAM with zero data/state loss. (Candidate for a future ADR once implemented.)
11. **Canvas rendering architecture (2026-12-10)**: Use native CoreAnimation (`CALayer`) layering (static frozen desktop backing layer, mask layer, committed annotation layer, active dirty-rect layer) + `setNeedsDisplay(_ dirtyRect)` rather than custom Metal shader pipelines, unless empirical benchmarks later isolate a specific pixel kernel bottleneck.

## Governance & Documentation

12. **Measurement-first discipline (2026-12-10)**: Stage 0 establishes reproducible SLOC and real-machine benchmarks before any `Sources/` edits.
13. **Four-stage gated rollout (2026-12-10)**: Stage 0 (snapshot + ruler + wiki) -> Stage 1 (modular win-win refactor with full test/smoke gates per batch) -> Stage 2 (re-measurement & gap arbitration) -> Stage 3 (ADR & wiki closure).
14. **Documentation separation (2026-12-10)**: Cross-session history lives in `docs/wiki/`; `GLOSSARY.md` remains purely product domain vocabulary devoid of implementation details; new ADRs are added sparingly only when decisions are hard to reverse, surprising without context, and represent real trade-offs.

## Related Pages

- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md)
- [stage1-parallel-wave-plan.md](stage1-parallel-wave-plan.md)
- [user-preferences.md](user-preferences.md)
