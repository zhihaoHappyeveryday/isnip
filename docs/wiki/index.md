# iSnip Chief-of-Staff Wiki

Cross-session historical record for the first-principles code-slimming and performance/resource refactoring effort. Every claim is dated and anchored to a repository commit; do not treat pages as live documentation of unverified current code.

## Decisions

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md) — The 14 architectural boundaries, SLOC/performance criteria, and parity guarantees settled on 2026-12-10.

## Baselines

- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md) — Empirical SLOC, test suite, bundle size, idle footprint, and A1–A4 hotspot measurements anchored at `isnip-integrated@ba740d6`.
- [wave1-integrated-results-2026-12-10.md](wave1-integrated-results-2026-12-10.md) — Integrated Wave 1 (1A + 1B + 1D) verification gate, Tier A 24×–4,400× perf/memory wins, and empirical SLOC reality check at `isnip-integrated@e225c4f`.
- [wave2-integrated-results-2026-12-10.md](wave2-integrated-results-2026-12-10.md) — Integrated Wave 2 (1C + 1E) & full Stage 1 gate (479/479 passed, 7/7 smoke), real 20×4K −590.8 MiB pin spill, 11.4× PNG validation peak drop, and Stage 1 ledger at `isnip-integrated@b455d71`.
- [stage2-deep-perf-results-2026-12-10.md](stage2-deep-perf-results-2026-12-10.md) — Integrated Stage 2 (2A + 2B) breakthroughs: 46.6×–55.8× real 20×4K hidden-pin memory drop (same `NSWindow` instances), 51.6× zero-diff 5K loupe, and 4.65× faster streaming PNG (202 ms, 51× lower peak than ImageIO) at `isnip-integrated@2eba7fb`.
- [stage25-results-2026-12-10.md](stage25-results-2026-12-10.md) — Integrated Stage 2.5 (3A + 3B + 3C) results & zero-UX-degradation gate verdicts: 75× zero-diff 5K loupe, 4.6×–11.8× zero-diff vImage blur, 1.25×–3.63× randomized-rect SIMD longshot, 2.4×–2.6× parallel OCR, and empirical preservation of ADR 0004 at `isnip-integrated@35cf038`.
- [stage3-final-summary-2026-12-10.md](stage3-final-summary-2026-12-10.md) — Stage 0 → Stage 3 final closure ledger after surgical cleanup (`Sources/` 28,390 → 25,100 SLOC, −11.6%), 512/512 gate pass, and ADR 0005 at `isnip-integrated@3863ace`.
- [zero-break-slimming-audit-2026-12-29.md](zero-break-slimming-audit-2026-12-29.md) — Empirical 3-tier code-reduction ceiling audit (30,417 raw lines / 26,996 SLOC), 9 Shift-Left pre-mortem findings, and ADR 0009 baseline anchored at `refactor/remove-translation@9d9c720`.

## Execution Plan

- [stage1-parallel-wave-plan.md](stage1-parallel-wave-plan.md) — Four-stage gated roadmap and Stage 1 two-wave parallel `git worktree` / fresh-session ownership map.
- [stage25-parallel-wave-plan.md](stage25-parallel-wave-plan.md) — Approved Stage 2.5 (3A / 3B / 3C) zero-overlap territories, two-subwave parallel execution plan, and zero-UX-degradation guardrails anchored at `isnip-integrated@e05c053`.

## Preferences

- [user-preferences.md](user-preferences.md) — Durable user preferences for communication style, coding methodology (`Implement Codebase Design`), and session hygiene recorded on 2026-12-10.
