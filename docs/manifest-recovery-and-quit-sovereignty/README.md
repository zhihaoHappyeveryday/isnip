# 贴图历史清单自愈与退出主权修复 · 执行清单与依赖

**状态**：全部 4 张工单实施完成并通过双轴复审与三道隔离门禁。分支：`refactor/remove-translation` · 基线：`f1e8736`（`v1.0.18`）· 实施提交：`af2b3a0..e7077ea`。 [设计规格](../manifest-recovery-and-quit-sovereignty-spec.md) · [ADR 0010](../adr/0010-manifest-recovery-and-quit-sovereignty.md) · [ADR 0002](../adr/0002-keep-closed-pins-by-date.md)

## 交付规则

- **垂直切片、逐票绿灯**：每张工单交付一条端到端可验证的用户行为与对应 TDD 回归测试，独立编译通过、测试全绿并原子提交于 `refactor/remove-translation`。
- **线性精简拓扑**：本修复聚焦同一条启动/退出主权状态机，拆为 4 张紧凑串行工单，每票可在单次上下文内高置信闭环。
- **隔离与边界红线**：全量单测与打包冒烟必须在独立临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` / `ISNIP_OUT_APP` 下运行；不改 `Info.plist`、`CHANGELOG.md`、`GLOSSARY.md`、`Package.swift` 或 `/Applications/iSnip.app`；不执行 `git push`（发版另行触发）。

## 依赖拓扑与可验证结果

```text
01 (清单两段分流静默自愈与独立报错)
  └──▶ 02 (空载免写盘必放行与剪贴板退出等待清理)
         └──▶ 03 (实阻全量盘点、双按钮逃生门与强退/强重启闭环)
                └──▶ 04 (双轴代码复审、三道隔离门禁与实证回填)
```

| 编号 / Ticket | 前置阻塞 | 状态 | 可验证结果 |
|---|---|---|---|
| [01 贴图历史清单两段分流静默自愈与独立不可读报错](issues/01-manifest-two-stage-recovery-and-error-copy.md) | 无 | `done` | 正常清单零开销快路径；旧版/混合/损坏 JSON 静默单文件备份（`corrupt.json`）并重写纯净新版清单且不删磁盘原图；瞬时 I/O 错误保留原文件并报独立「贴图历史暂不可读」；两条旧单测迁移为权限无关夹具。 |
| [02 空载退出/重启免写盘必放行与剪贴板退出等待清理](issues/02-idle-quit-passthrough-and-clipboard-waiter-cleanup.md) | `01` | `done` | 0 打开贴图且无待写/未裁定关闭记录时跳过清单重写直接放行退出与权限重启，并照常触发 `ready()` + `admit()` 拉起 `RestartWaiter`；剪贴板退出超时后及时清理该次 quit waiter。 |
| [03 退出实阻全量盘点、双按钮逃生门与强退/强重启闭环](issues/03-quit-blocker-inventory-and-force-quit-escape-hatch.md) | `02` | `done` | 真有未保全项时先干净回复 `quitReply(false)`，非系统关机时弹统一 2 按钮全量盘点确认框（可注入 seam 隔离单测）；确认「仍要退出 / 仍要重启」走一次性 `forceQuit` 释放窗口/子进程并按需拉起 `RestartWaiter`。 |
| [04 双轴代码复审、三道隔离质量门禁与实证回填](issues/04-dual-review-and-isolated-three-gates.md) | `03` | `done` | 完成 Standards + Spec 并行双轴复审与修复；三道隔离门禁（发布策略、全量 `swift test` 634/0 failures、深签名打包冒烟）全绿；实测结果已回填 ADR 0010 与工单状态。 |

## 验收标准（AC）与完成定义（DoD）

完整 AC-1 ~ AC-5 与 DoD 见 [设计规格 §4](../manifest-recovery-and-quit-sovereignty-spec.md#4-验收标准ac与完成定义dod)。
