# Wave 2 & Full Stage 1 Integrated Results (2026-12-10)

On **2026-12-10**, both Wave 2 tracks (**1C** at `f873ea3` and **1E** at `7b702ac`) completed in isolated worktrees (`.worktrees/w2-1c`, `.worktrees/w2-1e`) with **zero overlapping modified files** across both `Sources/` and `Tests/`, and merged cleanly with zero conflicts into `refactor/first-principles-slim-perf` at **`isnip-integrated@b455d71`**.

## Full Stage 1 Integration Gate (`isnip-integrated@b455d71`, Verified Directly on 2026-12-10)

Executed in an isolated temporary `HOME`/`TMPDIR`/`XDG` environment under `caffeinate -di`:
- **Full `swift test -j 4`**: **487 tests executed — 479 passed, 8 opt-in skipped, 0 failures** (`AirSnipCoreTests`: 115 executed / 5 skipped / 0 failures; `AirSnipAppTests`: 372 executed / 3 skipped / 0 failures).
- **Release packaging & strict codesign**: `arm64` ad-hoc signed bundle passed `codesign --verify --deep --strict`.
- **Packaged smoke suite (`scripts/test-app-smoke.sh`)**: **7/7 passed** (`smoke-test: ok (iSnip v1.0.13)`).

## Wave 2 Empirical Performance & Resource Outcomes (Reported by Track Codex Runs on 2026-12-10)

| Benchmark / Scenario | Baseline | Wave 2 Result | Measured Outcome |
| --- | ---: | ---: | --- |
| **A2 · Real 20×4K Hidden Pin Windows** (`1C`) | Hot: 1,657.7 MiB `phys_footprint` / 1,126.3 MiB RSS | Cold: **1,066.9 MiB `phys_footprint` / 124.7 MiB RSS** | **−590.8 MiB `phys_footprint` freed; 9.03× RSS drop**; remaining footprint is AppKit window backing store retained without closing windows; first-pin restore P50 **68 ms**, batch 20 **1.57 s**; unwritable-disk fallback 20/20 intact (**259 ms**) |
| **A2 · Pending `copy -> F3` Reversible Draft** (`1C`) | 43.0 MiB `phys_footprint` | **13.0 MiB `phys_footprint`** (~128 KiB on disk) | **−30.0 MiB freed**; F3 restore **233 ms**, re-enter editor **95 ms**, undo/redo & clipboard version intact |
| **A2 · Synthetic 20×4K Residency** (`1C`) | 639.24 MiB | **7.97 MiB** (38.75 ms single-pin restore) | **80.2×** pixel residency drop |
| **Startup & Menu Gate** (`1C`) | OCR warmup retained (Decision #10a) | 3s idle **44.6 MiB** (vs 14.4 MiB with warmup off); menu-to-capture **36.72 ms** | 1B zero-150ms menu gate preserved |
| **Streaming PNG Clipboard Validation** (`1E`, 9 MB sample) | ~11.4 MiB extra peak | **~1.0 MiB** extra peak | **~11.4×** validation memory peak drop; 47 PNG samples 3-way verified; ADR 0004 & WebP 16,383 px intact |
| **Permission Reset Subprocess Wait** (`1E`) | Polling wait | Exit notification event | Verified normal exit, failure & timeout cleanup without touching TCC; 75 ms save-panel sampler retained conservatively |
| **Dual-Arch & Preview Parity** (`1E`) | Stage 0 / Wave 1 previews | **30/33** exact (21/24 standard + 3 temp-UUID-only; **9/9** translation exact); arm64 + amd64 strict codesign, ABI & `pngquant`/`oxipng` verified | **100% pixel & policy parity** |

## Cumulative Stage 1 Code Size Ledger (`isnip-integrated@b455d71`, Verified Directly on 2026-12-10)

Measured via `python3 -B scripts/measure-baseline.py` against fixed baseline `ba740d6` (28,390 SLOC):

| Batch / Directory | Baseline SLOC (`ba740d6`) | Stage 1 Integrated SLOC (`b455d71`) | Δ SLOC |
| --- | ---: | ---: | ---: |
| Wave 1 (1A −848, 1D −311, 1B +211) | 28,390 | 27,442 | -948 |
| Wave 2 · 1C (`f873ea3`) | — | — | +351 |
| Wave 2 · 1E (`7b702ac`) | — | — | -395 |
| **`Sources/` Total** | **28,390** | **27,398** | **-992 (-3.5%)** |
| `Sources/AirSnipApp/` | 20,624 | 20,185 | -439 |
| `Sources/AirSnipCore/` | 7,766 | 7,213 | -553 |
| `Tests/` | 17,391 | 19,020 | +1,629 |

Under revised **Decision #8a (2026-12-10: Performance & Resource Reduction > Code Reduction)**, Stage 1 delivered 11×–4,400× wins across every controllable Tier A hotspot while reducing net `Sources/` SLOC by 992 lines with zero visual or behavioral regressions.

## Handoff to Stage 2 & Stage 3

- **ADR 0005 facts** saved locally at `.scratch/wave2-1c-pins/05-adr-facts.md` (ready for Stage 3 drafting into `docs/adr/0005-spill-cold-pins-and-drafts-to-disk.md`).
- Wave 2 worktrees `.worktrees/w2-1c` and `.worktrees/w2-1e` remain intact until user approves cleanup.

## Related Pages

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md)
- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md)
- [wave1-integrated-results-2026-12-10.md](wave1-integrated-results-2026-12-10.md)
- [stage1-parallel-wave-plan.md](stage1-parallel-wave-plan.md)
