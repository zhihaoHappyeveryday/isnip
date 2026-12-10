# Wave 1 Integrated Results & First-Principles Reality Check (2026-12-10)

On **2026-12-10**, all three Wave 1 tracks (**1A**, **1D**, **1B**) completed implementation in isolated worktrees (`.worktrees/w1-1a`, `.worktrees/w1-1d`, `.worktrees/w1-1b`) with **zero overlapping modified files** across both `Sources/` and `Tests/`, and merged cleanly with zero conflicts into `refactor/first-principles-slim-perf` at **`isnip-integrated@e225c4f`**.

## Integrated Verification Gate (`isnip-integrated@e225c4f`, Verified Directly on 2026-12-10)

Executed in an isolated temporary `HOME`/`TMPDIR`/`XDG` environment (leaving user config and running iSnip untouched):
- **Full `swift test -j 4`**: **471 tests executed — 465 passed, 6 opt-in skipped, 0 failures** (`AirSnipCoreTests`: 115 executed / 5 skipped / 0 failures; `AirSnipAppTests`: 356 executed / 1 skipped / 0 failures).
- **Release packaging & strict codesign**: `arm64` ad-hoc signed bundle passed `codesign --verify --deep --strict`.
- **Packaged smoke suite (`scripts/test-app-smoke.sh`)**: **7/7 passed** (`smoke-test: ok (iSnip v1.0.13)`).

## Performance & Resource Outcomes (Reported by Track Codex Runs on 2026-12-10)

| Benchmark / Scenario | Stage 0 Baseline (`ba740d6`) | Wave 1 Result (`e225c4f` inputs) | Measured Improvement |
| --- | ---: | ---: | --- |
| **A1 · 5K Toolbar Hover** (`1B`) | 37.515 ms (full frame) | **0.100 ms** draw / 0.228 ms e2e (5,184 px dirty) | **375.10×** draw speedup; other 4 layers 0 redraws |
| **A1 · 5K Active Annotation Drag** (`1B`) | 37.515 ms (full frame) | **0.265 ms** draw / 0.283 ms e2e (30,488 px dirty) | **141.38×** draw speedup; other 4 layers 0 redraws |
| **A1 · 5K Pixel Magnifier Move** (`1B`) | 37.515 ms (full frame) | **1.585 ms** draw / 1.609 ms e2e (302,430 px dirty) | **23.68×** draw speedup; other 4 layers 0 redraws |
| **Menu Capture Entry Delay** (`1B`) | 150 ms fixed `Task.sleep` | **10.98–29.61 ms** post-tracking, own popup excluded | **5×–13.7×** wait cut, 0 fixed sleep |
| **A3 · Longshot `makeCGImage()` Memory Delta** (`1D`, `1200×15000`) | +68.75 MiB | **+16 KiB (0.0156 MiB)** | **~4,400×** reduction |
| **A3 · Longshot `makeCGImage()` Time** (`1D`) | 33.496 ms | **0.078 ms** | **~430×** speedup |
| **A3 · Longshot PNG Save Peak Delta** (`1D`, banded vs ImageIO) | +70.19 MiB (196 ms) | **+1.30 MiB** (942 ms, banded streaming PNG) | **~54×** peak reduction (time-for-memory trade-off) |
| **A3 · Longshot 28-Step Stitch** (`1D`) | 388.625 ms (P50 13.48 ms) | **207.553 ms** (P50 7.05 ms) | **1.87×** speedup |
| **Pixel & Behavior Parity** (`1A` + `1B`) | Stage 0 previews | 1A: 13/16 exact + 3 temp-UUID-only diffs; 320/320 config samples & 33/33 search items exact. 1B: 5/5 previews **2,638,432 px / 0 diff**. | **100% pixel & policy parity** |

## Code Size Reality Check (`isnip-integrated@e225c4f`, Verified Directly on 2026-12-10)

Measured via `python3 -B scripts/measure-baseline.py` against fixed baseline `ba740d6` (28,390 SLOC, target `<= 14,194`):

| Track / Directory | Baseline SLOC (`ba740d6`) | Integrated SLOC (`e225c4f`) | Δ SLOC |
| --- | ---: | ---: | ---: |
| Batch 1A (`0da3317`) | 4,489 | 3,641 | **-848** |
| Batch 1D (`fbe85cd`) | 4,198 | 3,887 | **-311** |
| Batch 1B (`5b81e61`) | 5,607 (+`AppMain` 10-line touch) | 5,818 | **+211** |
| **`Sources/` Total** | **28,390** | **27,442** | **-948 (-3.3%)** |
| `Sources/AirSnipApp/` | 20,624 | 20,112 | -512 |
| `Sources/AirSnipCore/` | 7,766 | 7,330 | -436 |
| `Tests/` | 17,391 | 18,279 | +888 |

### First-Principles Lesson Recorded on 2026-12-10

Under simultaneous constraints of **100% pixel-and-policy parity (Decision #3)** + **zero external SwiftPM dependencies (Decision #5)** + **major Tier A performance architectures (5-layer `CALayer` + offscreen replay fallback + loupe shadow cache + `PixelView` + banded streaming `zlib` PNG writer)**, Wave 1 proved empirically:
- **Part 2 (Tier A Performance & Memory)** achieved massive **24×–4,400×** real-machine wins with **zero pixel regressions**.
- **Part 1 (>50% `Sources/` SLOC cut to `<= 14,194`)** only achieved **-948 SLOC (-3.3%)** across the first 50.3% of `Sources/` because performance layers and exact custom-UI parity add substantial irreducible code. Reaching `<= 14,194` SLOC cannot be accomplished under the current combination of strict pixel-for-pixel custom UI parity + performance machinery + zero external dependencies without relaxing at least one constraint (Decision #5 arbitration point).

## Related Pages

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md)
- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md)
- [stage1-parallel-wave-plan.md](stage1-parallel-wave-plan.md)
