# 0010：贴图历史清单按错分流自愈、最新格式为准与退出主权边界

**状态：已实施并通过三道隔离质量门禁。** 2026-12-30 · 基线 `refactor/remove-translation@f1e8736`（`v1.0.18`）· 实施提交 `af2b3a0..e7077ea`。修订 [ADR 0002](0002-keep-closed-pins-by-date.md) 中“旧格式持久记录仍可恢复”条款及 Batch 4 #18 对不可读清单的处理边界。

## Context · 生产退出死锁暴露了三处底层契约冲突

`v1.0.18` 发布后，真实用户机遇到不可恢复的退出/重启死锁：

1. **确定性格式失败被当成瞬时 I/O 无限重试**：`ClosedPinHistory.loadManifest()` 把 `DecodingError`（如旧版清单缺字段或 JSON 损坏）与权限/锁等瞬时 I/O 错误混为一谈，置 `unreadableManifest = true` 并复用 `.saveLimit` 误报「无法保存可恢复贴图数」。此后每次重启、退出都重读同一份注定解码失败的文件，永不自愈。
2. **退出主权倒置且无逃生门**：`prepareQuit` 只要看到 `unreadableManifest == true`，哪怕内存中既无打开的贴图、也无未落盘关闭记录，也一票否决 `退出`、`重启应用` 与 `重置权限`；甚至在 `count == 0` 且零变更时也尝试重写清单。拦截后只弹笼统的「文件或贴图历史尚未保全，已取消退出」，没有任何强制退出入口。
3. **相邻黑盒阻断并存**：已关闭贴图的失败文件保存任务留在 `SaveOperations.jobs` 中持续拦截退出却不指明原因；剪贴板退出等待超时后旧 quit waiter 未清理。

## Decision · 最新格式为准、按错分流自愈、确立退出主权与逃生门

1. **一切以最新版本格式为准，不保留历史字段兼容分支**：`PinFiles` 维持最新严格结构（不回加 `baseName: String?` 或旧版无指纹记录的 `adoptedLegacyFile` 接管代码），零历史兼容债务。
2. **清单加载两段错误分流（文件 I/O 错误 vs 确定性格式损坏）**：
   - **独立两段 `do/catch`**：先读文件字节（`Data(contentsOf:)`），非 `.fileReadNoSuchFile` 的读取错误归为**瞬时 I/O 不可读**；读到字节后再做 JSON 解码，解码失败归为**确定性格式损坏**。
   - **逐条容错 + 顶层结构校验**：顶层 JSON 对象存在 `records` 或 `filesToRemove` 之一时，`effectiveLimit` 与各条目均采用 `Lossy<T>` 容错解码——保留合法的 `effectiveLimit`（夹紧到合法范围）与全部符合最新版结构的记录/待清理项，仅跳过不合最新版结构或字段损坏的条目（**绝不删除磁盘上原有 PNG/TXT 图片文件**）。若顶层既无 `records` 也无 `filesToRemove`（如 `{}` 或无关 JSON），或整份语法损坏，按彻底损坏重置为空清单（沿用当前 `config.pinHistoryLimit`）。
   - **单文件备份与降级保底**：发生跳过或彻底重置时，将原始字节原子覆写备份为单文件 `config.pin-history.corrupt.json`（零目录扫描、零堆积），再原子重写纯净的最新版清单并清空 `unreadableManifest`。**若备份或重写磁盘本身失败**（如目录只读/盘满），回退保持 `unreadableManifest = true`（不伪装修复成功，依靠下述空载必放行仍不卡退出）。
   - **静默自愈 + 独立 I/O 报错**：格式损坏或旧版跳过自动修复成功后**静默完成**（留 `corrupt.json` 备份与日志，不弹启动提示，避免升级首启制造惊吓噪音）。瞬时 I/O 不可读继续保留原清单不动并维持 Batch 4 #18 的 `unadjudicatedCloses` 暂存保护，上报独立的 `.manifestUnreadable`（「贴图历史暂不可读 / 请检查目录权限或磁盘状态」）；`.saveLimit` 仅用于修改可恢复贴图数写入失败。
3. **退出主权与实阻确认逃生门**：
   - **空载免写盘必放行（保留 `ready()` + `admit()`）**：当 `count == 0 && unadjudicatedCloses.isEmpty && !entries.contains(where: \.needsWrite)` 时，`prepareQuit` 跳过清单重写（即使 `unreadableManifest == true` 或目录只读也不阻断），但**必须仍调用 `ready()` 与 `attempt.admit()`**，确保 0 贴图下「重启应用 / 重置权限」照常拉起 `RestartWaiter` 且保持取消竞态正确。
   - **先 `quitReply(false)` 再弹全量盘点确认框（防模态嵌套与系统关机卡死）**：真有未保全项拦截退出时，`finish(false)` 先干净回复 `quitReply(sender, false)` 结束本次退出尝试并清理超时残留的剪贴板 quit waiter；监听 `NSWorkspace.willPowerOffNotification`，系统关机/注销时仅给非阻塞提示不弹阻塞框。用户主动退出/重启时在下一轮主循环弹统一 2 按钮确认框，**统一盘点当前全部实时未保全项**（失败/在途文件保存数 + 未写历史的贴图数 + 剪贴板发布中），默认按钮「取消」、破坏性次按钮「仍要退出」（重启流程为「仍要重启」）。弹窗通过可注入 seam 隔离，不阻塞自动化测试。
   - **一次性 `forceQuit` 闭环**：用户确认「仍要退出 / 仍要重启」后，调用一次性 `forceQuit(restartArguments:)`，携带本次捕获的重启参数放弃未保全项、关闭贴图窗；若为重启流程，照常创建并放行 `RestartWaiter` 拉起新实例，不把重启降级为只退不启。
4. **领域词典保持纯净**：本次不引入面向用户的新专有业务术语，不修改 [GLOSSARY.md](../../GLOSSARY.md)。

## Considered Options · 否决的备选方案

- **回加 `PinFiles.baseName: String?` 与旧版无指纹接管（`adoptedLegacyFile`）**：会让每个新版本永久背负旧版兼容分支与弱校验路径；用逐条容错自动迁移既能保住 `effectiveLimit` 和磁盘原图，又让代码与磁盘状态彻底收敛到最新版本。
- **保留最近 3 份带时间戳 `corrupt-<时间戳>.json` + 目录枚举删旧**：多出 ~35–45 行文件系统遍历清理逻辑且收益极低，单文件 `config.pin-history.corrupt.json` 原子覆写已完整覆盖排查留证与防堆积。
- **自动修复成功时在启动阶段弹 Toast**：用户升级后无操作即见提示容易误判为故障，静默自愈 + 备份更符合「一切以最新版为准」。
- **在 `quitReply(sender, false)` 之前直接弹 `NSAlert.runModal()`**：会造成 AppKit 退出模态循环嵌套、与 10 秒 `quitClock` 冲突、阻塞既有测试并在系统关机时卡死。
- **永不自动改名/重建损坏清单（维持 Batch 4 #18 对坏 JSON 的字面断言）**：无法区分永久损坏与瞬时故障，会让普通用户陷入必须进终端删文件才能恢复的死胡同。原有两条瞬时不可读单测改为权限无关的目录占位（`EISDIR`）或可注入读取钩子，继续守护瞬时 I/O 不变量。

## Consequences

- 从旧版（如 `v1.0.5`）升级到最新版本时，不合新版结构的旧历史记录不再由 `F3` 恢复，但其 PNG/TXT 原文件完好保留在日期目录中；`effectiveLimit` 与新版合法记录完整保留，首次启动静默洗净清单，永不阻塞退出或权限重启。
- Batch 4 #18 的两条单测（`testFirstCloseWaitsForManifestAndUnreadableManifestIsNotReplaced`、`testFirstPinClosedWhileManifestIsUnreadableSurvivesUntilAuthorityReturns`）改用权限无关夹具（避免 root 环境 `chmod 000` 失效），并新增覆盖旧版/损坏清单自愈、备份失败降级、空载放行（含 0 贴图重启 `RestartWaiter`）、全量实阻确认与强退/强重启闭环的回归测试。

## Verification Evidence（2026-12-30 实测回填）

- **提交链**：`af2b3a0`（Ticket 01）→ `6d49a5d`（Ticket 02）→ `eb11f8c`（Ticket 03）→ `e150999`（Standards + Spec 并行双轴复审修复：`isSystemPoweringOff` 取消复位、Prompt 代际防重入、`pendingForceQuit` 自动解武装与中英文文案收口）→ `e7077ea`（发版前 5 处边界加固：模态前景激活、权限弹窗/重置防重入、`requestRestart` 参数 `defer` 清理）。
- **门禁 1（发布策略）**：`python3 scripts/test-release-policy.py` → `release-policy: ok (iSnip v1.0.18, build 44)`。
- **门禁 2（全量隔离单测）**：独立临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` 下全量 `swift test` → `AirSnipCoreTests` 145 executed / 8 skipped / **0 failures**；`AirSnipAppTests` 489 executed / 12 skipped / **0 failures**（合计 634 executed / 0 failures，新增 14 条回归用例全绿）。
- **门禁 3（隔离打包与深度签名冒烟）**：独立 `ISNIP_OUT_APP` 下 `sh scripts/test-app-smoke.sh` → `PackagedSmokeTests.testPackagedApp` 通过（44.17s），`smoke-test: ok (iSnip v1.0.18)`。
