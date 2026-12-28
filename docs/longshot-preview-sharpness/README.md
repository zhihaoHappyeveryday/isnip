# 长截图侧边预览窗高清化 · 执行清单与依赖

**状态：全部 3 张 Ticket 已完成，双轴复审、三大隔离门禁与同口径 Release 实测均通过。** 分支：`refactor/remove-translation` · 改前基线：`50e596f` · 最终代码提交：`16d936b`。[设计规格与预演清单](../longshot-preview-sharpness-spec.md)

## 交付规则

- **垂直切片、逐票绿灯**：按 `01 → 02 → 03` 依赖顺序推进，每票独立编译、新增与回归测试全绿并独立提交。
- **零退化与红线约束**：不改 `GLOSSARY.md`、不新建 ADR、不改 OCR / Settings / `Info.plist` / `CHANGELOG.md`；全部测试、冒烟与 Release 对比在隔离临时环境运行，不干扰本机 `/Applications/iSnip.app`，不合并 `main`、不推送远端。

## 依赖拓扑与可演示结果

| 编号 / Ticket | 前置 | 可验证结果 |
|---|---|---|
| [01 长图画布高清抗锯齿缩略图与内容版本追踪](issues/01-longshot-canvas-hd-thumbnail.md) | 无 | 升级 `makeThumbnail` 为行优先自适应 `3×3` 抗锯齿超采样 + 1:1 精确复制 + 零拷贝单份预乘 `CGImage` + 溢出保护，并暴露仅随像素真实变更递增的 `contentVersion`，配套核心单测全绿。 |
| [02 侧边预览窗物理像素对齐、无预览窗全程跳过与静止帧去重](issues/02-preview-retina-sizing-skip-dedup.md) | 01 | 统一预览窗布局与 Retina 物理像素上限（`≤ 426 × 2400 px`），过宽选区无预览窗时全程跳过缩略图生成，静止无变化帧零重算且从头重截必刷新，配套 App 生命周期单测全绿。 |
| [03 同口径 Release 实证对照与三门禁验收](issues/03-empirical-proof-and-full-gates.md) | 01, 02 | 完成双轴 `code-review`、三道隔离门禁（`swift test` / `test-release-policy.py` / `test-app-smoke.sh`），产出并回填 M1 Release 改前 vs 改后实测对照数据。 |

## 验收标准（AC）

- **AC-1**：保持整张长图全览与 `156 pt` 宽度、无新增 UI 开关；有预览窗时按 `min(426, ceil(142 × scale))` 与 `min(2400, ceil((previewH - 14) × scale))` 对齐（异常 `scale` 回退 `1.0`）。
- **AC-2**：保留 `makeThumbnail(maxWidth:maxHeight:)` 签名与舍入公式；1:1 精确复制不模糊；缩小采用行优先 `min(3, span)` 自适应超采样、精确 `ky × kx[tx]` 除数（无暗条纹）、预乘优先（无黑边且 `RGB ≤ A`）、单份零拷贝 `Data → CGImage` 与溢出保护；1 px 细横线高倍率缩小后稳定保留对比度。
- **AC-3**：左右留白均 `< 176 pt` 时不创建预览窗且全程 `thumbnailImage == nil`；无像素变化的静止帧与无新增尾行结束态跳过重算；有像素变化、`undoLast`、`restartFromStart` 必刷新；结束会话立即释放归零，零后台常驻、零额外 COW 页拷贝。
- **AC-4**：M1 Release 耗时满足 1–2 屏 `≤ 1.5 ms`、6 屏峰值 `≤ 6 ms`、15 屏（`24,000 px`）`≤ 5 ms`；单帧仅分配单份 `Data`（MacBook 2× `≤ 1.8 MB`，5K 2× 硬顶 `≤ 2.6 MB`）。
- **AC-5**：不改 `GLOSSARY.md`、不新建 ADR、不触碰 OCR、`Info.plist`、`CHANGELOG.md`、Settings 与本机 `/Applications/iSnip.app`。

## 完成定义（DoD）

1. **DoD-1**：按 `01 → 03` 逐票绿灯提交于 `refactor/remove-translation`，最终工作区干净。
2. **DoD-2**：核心层与 App 层新增单测覆盖全部 AC 与 7 个 Shift-Left 陷阱并全部通过。
3. **DoD-3**：隔离环境下全量 `swift test`、`test-release-policy.py`、`test-app-smoke.sh` 全部通过。
4. **DoD-4**：双轴 `code-review`（Standards + Spec）无阻塞问题。
5. **DoD-5**：回填 M1 Release 改前 vs 改后实证对照（耗时、内存分配、细线保留度、静止帧跳过、COW 页拷贝为 0）。
