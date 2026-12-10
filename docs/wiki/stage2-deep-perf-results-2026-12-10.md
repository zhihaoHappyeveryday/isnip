# Stage 2 Deep Performance Breakthrough Results (2026-12-10)

On **2026-12-10**, following Decision #8a (Performance & Resource Reduction > Code Reduction), two zero-overlap Stage 2 tracks (**2A** at `5906fbe` and **2B** at `a9f73a9`) completed in isolated worktrees (`.worktrees/s2-2a-pin-backing`, `.worktrees/s2-2b-loupe-png`) and merged cleanly with zero conflicts into `refactor/first-principles-slim-perf` at **`isnip-integrated@2eba7fb`**.

## Stage 2 Final Integration Gate (`isnip-integrated@2eba7fb`, Verified Directly on 2026-12-10)

Executed in an isolated temporary `HOME`/`TMPDIR`/`XDG` environment under `caffeinate -di`:
- **Full `swift test -j 4`**: **487 tests executed — 479 passed, 8 opt-in skipped, 0 failures** (`AirSnipCoreTests`: 115 / 5 skipped / 0 failures; `AirSnipAppTests`: 372 / 3 skipped / 0 failures).
- **Release packaging & strict codesign**: `arm64` ad-hoc signed bundle passed `codesign --verify --deep --strict`.
- **Packaged smoke suite (`scripts/test-app-smoke.sh`)**: **7/7 passed** (`smoke-test: ok (iSnip v1.0.13)`).
- **Code size (`python3 -B scripts/measure-baseline.py`)**: `Sources/` **27,469 SLOC** (+71 SLOC over Stage 1 for all three Stage 2 breakthroughs combined; cumulative **−921 SLOC** vs `ba740d6`).

## Stage 2 Empirical Breakthroughs (Reported by Track Codex Runs on 2026-12-10)

| Hotspot | Before Stage 2 (`23b36f5`) | After Stage 2 (`2eba7fb`) | Net Improvement & Parity Proof |
| --- | ---: | ---: | --- |
| **2A · Real 20×4K Hidden Pin Windows** (`PinWindowController` + `PinAnnotationState`, +13 SLOC) | 1,658.9 MiB hot → 1,066.9 MiB cold (1.56×) | **35.6 MiB cold** (4 independent 1st-cold runs **29.8–35.6 MiB**, **46.6×–55.8×**); RSS **1,062.9 → 97.8 MiB (10.9×)**; 2nd consecutive cold **53.1–54.0 MiB** (malloc heap cache) | **−1,623 MiB real-window reduction** via `1×1` transparent, click-through, non-activating refresh before `orderOut`, **preserving all 20 original `NSWindow` instances & window numbers**; WindowServer `phys_footprint` also dropped (`1,057M → 976M`), proving zero memory-shifting; restore P50 **65.9 ms** first / **1.98 s** batch; unwritable-disk fallback 20/20 hot restore in **137 ms** |
| **2B-1 · 5K Pixel Magnifier Move** (`CaptureOverlayController`, +58 SLOC total for 2B) | 1.499 ms draw / 1.606 ms P95 (25× vs 37.515 ms) | **0.727 ms draw / 0.781 ms P95** (**51.6×** vs 37.515 ms); toolbar hover **0.072 ms (521×)**; drag annotation **0.263 ms (142.6×)** | Other 4 layers **0 redraws**; 5 UI previews (**2,638,432 px**) byte-identical PNGs; 64 multi-position 1×/2× loupe frames (**77,376,000 px × 3 rounds**) **0 pixel diffs** |
| **2B-2 · Longshot Banded Streaming PNG** (`LongshotEngine`, `1200×15000`) | 899.3 ms (prev 942 ms), +0.98 MiB extra peak, 2,534,954 B | **202.4 ms**, **+1.38 MiB** extra peak, **2,396,734 B** | **4.44×–4.65× faster** (matching native ImageIO 199.2 ms while keeping extra peak **51× lower** than ImageIO's +70.17 MiB); 18,000,000 px + alpha + 144 DPI 100% lossless |

## ADR 0005 Handoff Update (2026-12-10)

Supplementing `.scratch/wave2-1c-pins/05-adr-facts.md`: plain `orderOut` or resizing to `1×1` does not release AppKit's ~1 GiB graphics backing store across 20×4K windows. Only after lossless PNG spill and verification succeed does the original `NSPanel` shrink to `1×1`, perform a single transparent, click-through, non-activating refresh, and immediately `orderOut`. Reveal restores the exact same `NSWindow` instance, saved frame, and Z-order; pending writes or write failures stay on hot RAM bitmaps; annotation overlay temporary yield never triggers cooling.

## Related Pages

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md)
- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md)
- [wave1-integrated-results-2026-12-10.md](wave1-integrated-results-2026-12-10.md)
- [wave2-integrated-results-2026-12-10.md](wave2-integrated-results-2026-12-10.md)
