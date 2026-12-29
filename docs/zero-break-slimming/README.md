# 零破坏代码瘦身与巨石拆模 · 执行清单与依赖

**状态**：全部 5 张工单实施、双轴复审、三道隔离门禁、文档实证回填与 `v1.0.18-beta-6` 深度签名包均已完成（最终代码提交 `03ea2c5`）。分支：`refactor/remove-translation` · 基线：`9d9c720`（`Sources/` 47 → 50 文件 / `30,417 → 29,639` 物理行 / `26,996 → 26,297` SLOC，实测净减 `−778` 行 / `−699` SLOC）。[设计规格](../zero-break-slimming-spec.md) · [ADR 0009](../adr/0009-zero-break-slimming-ceiling.md) · [2026-12-29 全仓实测账本](../wiki/zero-break-slimming-audit-2026-12-29.md)

## 交付规则

- **垂直切片、逐票绿灯**：每票完成独立可验证的端到端目标、独立编译通过、对应测试全绿并原子提交于 `refactor/remove-translation`。
- **精确依赖拓扑（双轨可并行前沿）**：`01` 与 `03` 触及完全不相交的模块边界，均可立即启动；`02` 受 `01` 阻塞（共享编解码与长截图抓帧文件）；`04` 受 `03` 阻塞（先在单文件内去重再做 4 文件纯结构拆分）；`05` 受 `02` 与 `04` 共同阻塞。
- **隔离与边界红线**：全量单测与打包冒烟必须在独立临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` / `ISNIP_OUT_APP` 下执行；不改 `Info.plist` 版本号、`CHANGELOG.md`、`GLOSSARY.md`、`Package.swift` 外部依赖与 `/Applications/iSnip.app`；零干扰本机生产实例；不执行 `git push`。

## 依赖拓扑与可验证结果

```text
01 (清除生产死代码与空转 ROI) ──▶ 02 (AirSnipCore 去重与精度护栏) ──┐
                                                                      ├──▶ 05 (双轴复审、三门禁与实测回填)
03 (AirSnipApp 零测改去重)   ──▶ 04 (拆 CaptureOverlay 为 4 文件)  ──┘
```

| 编号 / Ticket | 前置阻塞 | 状态 | 预计 `Sources/` 净变化 | 可验证结果 |
|---|---|---|---:|---|
| [01 清除生产无用代码与空转探针并重建现役测试](issues/01-remove-dead-prod-code-and-roi-probe.md) | 无 | `done` | ~−455 行 | 生产彻底清除 `rowHash`、同步旧压缩 API、空转 `LongshotROI` 与测试专用 `remember` 重载；长截图自动滚动不再拉起废弃 `SCStream`；测试升级为覆盖现役 `clipboardPNG` + `PNGFileDelivery` 双压缩链路并保住 80 组 `LongshotCrop` 校验。 |
| [02 `AirSnipCore` 零退化去重与精度护栏](issues/02-core-zero-regression-dedup-and-guardrails.md) | `01` | `done` | ~−240 ~ −320 行 | `PixelBufferRGBA` 吸收不透明快路径并删除 `LongshotCaptureSource.raster`；完成 `BoxBlurEngine`、`PNGFileValidation`、`VP8LLosslessEncoder`、标注几何与配置/OCR 死符号零退化清理，核心单测与像素/计时护栏全绿。 |
| [03 `AirSnipApp` 零测试改动去重清理](issues/03-app-zero-test-change-dedup.md) | 无 | `done` | ~−290 ~ −440 行 | 清理 App 层确认 0 调用死符号（含 `MagpieDesignSystem`、`ToastHUD`、`SystemServices`、`AppMain`、`PinWindowController`、`CaptureOverlayController` 等跨文件重复），不修改任何测试文件且全部既有单测原样全绿。 |
| [04 拆分 `CaptureOverlayController` 为 4 个职责文件](issues/04-split-capture-overlay-into-four-files.md) | `03` | `done` | ~+15 ~ +20 行 | 将 6 千行巨石按顶层职责拆为 4 个清晰文件并删除原文件；守住 `OverlayCanvasView` 187 处 `private` 与 6 个局部类型零外泄，原样全部单测全绿。 |
| [05 双轴代码复审、三道隔离门禁与实测回填](issues/05-review-isolated-gates-and-empirical-backfill.md) | `02`, `04` | `done` | 0 行（含复审修复与文档回填） | 完成 Standards + Spec 双轴复审与复审修复（`03ea2c5`）、三道隔离门禁全绿（620/620 单测 + 深签名冒烟）与 `v1.0.18-beta-6` 双架构包，实测数据已回填 `ADR 0009`、`docs/wiki/` 与设计规格。 |

## 验收标准（AC）与完成定义（DoD）

完整 AC-1 ~ AC-8 与 DoD-1 ~ DoD-5 见 [零破坏瘦身设计规格](../zero-break-slimming-spec.md#3-验收标准ac与完成定义dod)。
