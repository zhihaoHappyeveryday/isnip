# 首次 OCR 慢响应透明提示 · 执行清单与依赖

**状态**：全部 2 张工单已完成并通过双轴复审与三道隔离门禁（`bce5d62` → `e8e4bb5`）。分支：`refactor/remove-translation` · 基线：`aceb9eb`（`v1.0.18`）。[设计规格](../ocr-cold-start-feedback-spec.md)

## 交付规则

- **垂直切片、精简高效**：本需求改动面集中，拆为 2 张紧凑串行工单（端到端功能+TDD 回归 → 双轴复审+隔离门禁与回填），每票在单次上下文内高置信闭环。
- **隔离与边界红线**：单测与打包冒烟必须在独立临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` / `ISNIP_OUT_APP` 下运行；不引入后台预编译进程、不写 `UserDefaults`、不改 `GLOSSARY.md`、`Info.plist`、`CHANGELOG.md`、`Package.swift` 或 `/Applications/iSnip.app`；不执行 `git push`（发版另行触发）。

## 依赖拓扑与可验证结果

```text
01 (首次 OCR 2.5s 慢响应透明提示与双模式回归测试)
  └──▶ 02 (双轴代码复审、三道隔离门禁与实证回填)
```

| 编号 / Ticket | 前置阻塞 | 状态 | 可验证结果 |
|---|---|---|---|
| [01 首次 OCR 2.5 秒慢响应透明提示（结果窗与静默复制双模式）](issues/01-ocr-first-run-slow-warmup-feedback.md) | 无 | `done` | 未预热语言且非超长图等待超 2.5s 时，结果窗显示中英文初始化主副文案与取消按钮，静默模式保持原 Toast 标题并升级副标题且可点取消；仅 `hasText == true` 记为已预热；进入救援或取消/完成立即清理；新增时钟注入 TDD 回归用例与既有 OCR 单测全绿（37/37）。 |
| [02 双轴代码复审、三道隔离质量门禁与实证回填](issues/02-dual-review-and-isolated-verification.md) | `01` | `done` | 完成 Standards + Spec 并行双轴复审与修复（`e8e4bb5`）；三道隔离门禁全绿（发布策略 OK、全量 `swift test` 638/0、深签名打包冒烟 `smoke-test: ok`）；实测结果已回填设计规格与工单。 |

## 验收标准（AC）与完成定义（DoD）

完整 AC-1 ~ AC-3 与 DoD 见 [设计规格 §4](../ocr-cold-start-feedback-spec.md#4-验收标准ac与完成定义dod)。
