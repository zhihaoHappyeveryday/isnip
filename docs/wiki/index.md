# iSnip Chief-of-Staff Wiki

Cross-session historical record for the first-principles code-slimming and performance/resource refactoring effort. Every claim is dated and anchored to a repository commit; do not treat pages as live documentation of unverified current code.

## Decisions

- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md) — The 14 architectural boundaries, SLOC/performance criteria, and parity guarantees settled on 2026-12-10.

## Baselines

- [stage0-baseline-2026-12-10.md](stage0-baseline-2026-12-10.md) — Empirical SLOC, test suite, bundle size, idle footprint, and A1–A4 hotspot measurements anchored at `isnip-integrated@ba740d6`.
- [wave1-integrated-results-2026-12-10.md](wave1-integrated-results-2026-12-10.md) — Integrated Wave 1 (1A + 1B + 1D) verification gate, Tier A 24×–4,400× perf/memory wins, and empirical SLOC reality check at `isnip-integrated@e225c4f`.
- [wave2-integrated-results-2026-12-10.md](wave2-integrated-results-2026-12-10.md) — Integrated Wave 2 (1C + 1E) & full Stage 1 gate (479/479 passed, 7/7 smoke), real 20×4K −590.8 MiB pin spill, 11.4× PNG validation peak drop, and Stage 1 ledger at `isnip-integrated@b455d71`.

## Execution Plan

- [stage1-parallel-wave-plan.md](stage1-parallel-wave-plan.md) — Four-stage gated roadmap and Stage 1 two-wave parallel `git worktree` / fresh-session ownership map.

## Preferences

- [user-preferences.md](user-preferences.md) — Durable user preferences for communication style, coding methodology (`Implement Codebase Design`), and session hygiene recorded on 2026-12-10.
