# 03: 同口径 Release 实证对照与三门禁验收

**What to build:** 对已完成的长截图预览高清化改动执行双轴代码复审、三大隔离质量门禁以及同机 Release 改前 vs 改后实证对比，把可核验的耗时、内存、细线保留度与去重跳过证据回填至规格与票据文档。

**Blocked by:** 01: 长图画布高清抗锯齿缩略图与内容版本追踪, 02: 侧边预览窗物理像素对齐、无预览窗全程跳过与静止帧去重

**Status:** ready-for-agent

- [ ] 完成 Standards + Spec 双轴 `code-review`，确认无阻塞或未修复边界隐患，且未越界触碰 `GLOSSARY.md`、ADR、OCR、Settings、`Info.plist`、`CHANGELOG.md` 与 `/Applications/iSnip.app`。
- [ ] 在隔离临时环境下跑通三道质量门禁：全量 `swift test`（0 失败）、发布策略校验通过、打包冒烟与严格深度签名校验通过。
- [ ] 在本机 M1 Release 模式下同口径对比基线 `50e596f` 与最终提交：实测 1–2 屏（`≤ 1.5 ms`）、6 屏峰值（`≤ 6 ms`）、15 屏 `24,000 px`（`≤ 5 ms`）耗时、单帧分配内存（MacBook 2× `≤ 1.8 MB`、5K 2× 硬顶 `≤ 2.6 MB`）、1 px 细线对比度保留改善、无变化静止帧跳过次数与 `pagesCopied == 0`。
- [ ] 将完整实证结果回填至规格文档第 5 节与票据清单，更新全部票据状态为 `done`，保持分支提交与工作区干净。
