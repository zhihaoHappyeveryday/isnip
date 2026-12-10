# Stage 0 Empirical Baseline (2026-12-10)

All measurements below were collected on **2026-12-10** against snapshot commit **`isnip-integrated@ba740d6`** on branch `refactor/first-principles-slim-perf`.

## Host Environment (2026-12-10)

- Hardware: Apple M1 (`arm64`), 8 physical / 8 logical cores, 16 GiB RAM (`17,179,869,184 B`), 16 KiB VM pages.
- OS / Toolchain: macOS 27.0.1 (`26A434`), Swift 6.4.2.
- Verification tools added in Stage 0 (without touching `Sources/`):
  - `scripts/measure-baseline.py` — reproducible SLOC counter anchored to `ba740d6` (Markdown & `--json`).
  - `Tests/AirSnipCoreTests/BaselineBenchmarkTests.swift` — 5 opt-in benchmarks (`ISNIP_RUN_BASELINE_BENCH=1`; skipped in default `swift test`).

## Code Size Baseline (`isnip-integrated@ba740d6`)

Verified directly via `python3 scripts/measure-baseline.py` on 2026-12-10:

| Directory | Files | Physical lines | Baseline SLOC | Stage 0 SLOC |
| --- | ---: | ---: | ---: | ---: |
| `Sources/` | 41 | 31,597 | **28,390** | 28,390 |
| `Sources/AirSnipApp/` | 25 | 22,892 | 20,624 | 20,624 |
| `Sources/AirSnipCore/` | 16 | 8,705 | 7,766 | 7,766 |
| `Tests/` | 33 -> 34 | 18,771 -> 19,054 | 17,391 | 17,654 |
| `scripts/` | 6 -> 7 | 511 -> 684 | 428 | 579 |

- **Fixed `Sources/` SLOC target**: `<= 14,194` SLOC (minimum net cut: **14,196 SLOC**).

## Test, Build, and Smoke Baseline (Reported by Codex on 2026-12-10)

All runs executed in isolated temporary `HOME`/`TMPDIR`/`XDG` directories without modifying user configuration or touching the user's running iSnip instance:

- **Full `swift test` (Debug)**: 453 test cases — **446 passed, 2 failed, 5 skipped** (`BaselineBenchmarkTests` opt-in), wall time **260.75 s** (`AirSnipCoreTests`: 104 passed / 5 skipped; `AirSnipAppTests`: 342 passed / 2 failed).
  - **Flake / environment note (2026-12-10)**: In the full run, 1 clipboard PNG test received an unquantized original PNG and 1 settings menu test window failed to acquire keyboard focus (3 assertions across 2 cases). Targeted reruns passed **2/2**. Future Stage 1 verification must treat full-suite flakiness transparently rather than silently ignoring it.
- **`scripts/build-app.sh` (`arm64`, ad-hoc sign `-`)**: Passed `codesign --verify --deep --strict`; cold build **58.93 s** (Swift build 54.76 s); unpacked bundle 8 regular files = **12,521,931 B** (~11.94 MiB), main Mach-O binary = **8,711,488 B** (~8.31 MiB).
- **`scripts/test-app-smoke.sh`**: **7/7 passed**, wall time **51.63 s** (including incremental rebuild).
- **`--window-capture-self-test`**: Blocked by Screen Recording permission preflight; skipped without modifying permissions.

## Real-Machine Performance & Resource Benchmarks (Reported by Codex on 2026-12-10)

### A1 — 5K Canvas Redraw (`BaselineBenchmarkTests.testA1CanvasRedraw`, release, 40 rounds)

Off-screen Core Graphics draw of identical 5120x2880 frozen background, mask, and 24 annotations, varying only clip rect:

| Region | Pixels | Area ratio | Mean / P50 / P95 (ms) | Speedup vs Full |
| --- | ---: | ---: | ---: | ---: |
| 5120x2880 full frame | 14,745,600 | 1.00x | 37.515 / 37.514 / 37.817 | 1.00x |
| 200x200 dirty rect | 40,000 | 368.64x | 0.285 / 0.296 / 0.314 | **131.42x** |
| 266x357 magnifier rect | 94,962 | 155.28x | 0.428 / 0.421 / 0.476 | **87.74x** |

### A2 — 20x 4K Pin Residency & Isolated Idle App Footprint (2026-12-10)

Synthetic 20x `3840x2160` mmap-backed fully populated bitmaps (`663,552,000 B` raw pixels) vs lossless PNG spill to disk (`3,350,840 B` on disk):

| State | `phys_footprint` |
| --- | ---: |
| Before loading | 5,653,224 B (5.391 MiB) |
| 20 decoded 4K images resident | **669,762,760 B (638.736 MiB)** |
| After PNG spill + release all bitmaps | **7,717,608 B (7.360 MiB)** (**86.78x reduction**) |
| Restore + populate 1 image from PNG | 41,386,800 B (39.470 MiB), decode time **38.949 ms** |

Isolated built `.app` (unique bundle/env, empty history, auto-update & global hotkeys disabled), sampled at **3.009 s** post-launch:
- `phys_footprint`: **52,479,032 B (50.048 MiB)** (peak 55,460,920 B)
- `RSS`: **126,451,712 B (120.594 MiB)**

### A3 — Longshot Stitch & Export Peak (`BaselineBenchmarkTests.testA3LongshotStitchAndExport`, release)

`LongshotCanvas` stitching 28 steps x 500 rows on `1200x1000` viewport to **`1200x15000`**:
- Stitch time (excl. synthetic frame gen): **388.625 ms**; per-step Mean / P50 / P95: **13.721 / 13.475 / 13.735 ms**.
- Export `makeOutput().makeCGImage()` (excl. file encoding): **33.496 ms**.
- Process `phys_footprint`: start **5.38 MiB** -> pre-export peak **101.30 MiB** -> post-export peak **170.05 MiB** (export adds **+68.75 MiB**, matching a full duplicate output RGBA buffer).

### A4 — Image Encoding & Vision OCR (release)

`ImageEncoder.encode` (1 warmup + 7 measured runs, scale 2, PNG without `pngquant`/`oxipng`):

| Dimensions | Format | Mean / P50 / P95 (ms) | Output size |
| --- | --- | ---: | ---: |
| 2880x1800 | PNG | 31.678 / 31.667 / 32.099 | 107,104 B |
| 2880x1800 | WebP (VP8L) | 16.300 / 16.216 / 16.643 | 5,534 B |
| 2880x1800 | JPEG (0.92) | 9.503 / 9.426 / 9.759 | 493,257 B |
| 1200x6000 | PNG | 45.259 / 44.924 / 47.337 | 165,399 B |
| 1200x6000 | WebP (VP8L) | 22.188 / 21.957 / 23.549 | 7,754 B |
| 1200x6000 | JPEG (0.92) | 14.880 / 14.171 / 18.050 | 685,246 B |

`LocalVisionOCR.recognizeInBackground` on synthetic `1200x450` English image:
- Run 1 (with macOS ANE compilation service active): first request **61,721.363 ms**; warm Mean / P50 / P95 **70.848 / 66.252 / 90.428 ms**.
- Run 2 (fresh process, warm OS cache): first request **268.634 ms**; warm Mean / P50 / P95 **56.204 / 56.180 / 57.899 ms**.

## Related Pages

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md)
- [stage1-parallel-wave-plan.md](stage1-parallel-wave-plan.md)
