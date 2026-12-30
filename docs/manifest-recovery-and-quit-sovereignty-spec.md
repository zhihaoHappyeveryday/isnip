# 贴图历史清单自愈与退出主权修复 · 设计规格

- **日期**：2026-12-30
- **分支 / 基线**：`refactor/remove-translation` @ `f1e8736`（`v1.0.18`，build `44`）
- **关联决策**：[ADR 0010](adr/0010-manifest-recovery-and-quit-sovereignty.md) · [ADR 0002](adr/0002-keep-closed-pins-by-date.md) · [执行清单](manifest-recovery-and-quit-sovereignty/README.md)
- **领域词典**：[GLOSSARY.md](../GLOSSARY.md) 保持零改动

---

## 1. 背景与第一性原理根因

`v1.0.18` 上线后，升级自旧版或磁盘历史清单异常的用户触发了无法恢复的退出/重启死锁：

1. **确定性格式错与瞬时 I/O 错混为一谈**：启动加载 `config.pin-history.json` 时，任何非 `.fileReadNoSuchFile` 错误（包括 `v1.0.5` 旧格式缺 `baseName` 或 JSON 截断损坏导致的 `DecodingError`）都会置 `unreadableManifest = true` 并复用 `.saveLimit` 误报「无法保存可恢复贴图数」。此后每次退出或重启重复解码同一份损坏文件，永不自愈。
2. **退出主权倒置且无逃生门**：`prepareQuit` 只要看到 `unreadableManifest == true` 就否决 `退出`、`重启应用` 和 `重置权限`——即使内存中 0 张贴图、0 条待写记录；甚至在 `count == 0` 且零变更时也执行 `mkstemp + rename` 重写清单。阻断后只弹笼统的「文件或贴图历史尚未保全，已取消退出」，无强制退出途径。
3. **相邻退出黑盒阻断**：已关闭贴图的失败文件保存滞留后台持续拦截退出却不明示原因；剪贴板退出等待超时后未释放该次 quit waiter。

---

## 2. 目标架构与核心契约（已通过 `/grill-with-docs` Q1–Q12 与 Pre-mortem 审校）

### 2.1 清单加载：最新格式为准 + 两段错误分流 + 静默自愈

- **最新格式为准**：`PinFiles` 维持最新严格结构（`baseName: String` + 严格 `FileID`），不回加旧版可选字段或弱指纹接管代码。
- **快路径零额外开销**：
  1. **第一段 `do/catch`（文件读取 I/O）**：调用 `Data(contentsOf: manifestURL)`。
     - `CocoaError.fileReadNoSuchFile`：首次安装/无历史，直接返回。
     - 其他任何读取错误（权限拒绝、文件锁、目录占位、卷异常等）：视为**瞬时 I/O 不可读**——原文件一字不动，置 `unreadableManifest = true`，保留 Batch 4 #18 的 `unadjudicatedCloses` 内存暂存，首次上报独立的 `.manifestUnreadable`（「贴图历史暂不可读 / 请检查目录权限或磁盘状态」）。
  2. **第二段 `do/catch`（JSON 解码）**：
     - **99.9% 正常快路径**：直接 `JSONDecoder().decode(Manifest.self, from: data)`，零 `Lossy` 包装开销、零额外写盘。
     - **异常兜底（仅当 `Manifest` 抛出 `DecodingError`）**：按 `TolerantManifest` 逐条容错解码（`effectiveLimit: Lossy<Int>?`、`records: [Lossy<Record>]?`、`filesToRemove: [Lossy<PinFiles>]?`）。
       - 顶层至少含 `records` 或 `filesToRemove` 之一：保留夹紧后的合法 `effectiveLimit` 与全部合法最新版记录/待清理项，跳过旧版或不合结构的条目（**绝不删磁盘上的旧 PNG/TXT 原文件**）。
       - 顶层结构缺失（如 `{}`、数组、截断 JSON 等）：重置为空清单，沿用当前 `config.pinHistoryLimit`。
     - **单文件备份与重写**：将损坏前原始字节原子覆写备份为单文件 `config.pin-history.corrupt.json`（与 `manifestURL` 同目录，零目录枚举、永不堆积），随即原子写回纯净最新版清单，清空 `unreadableManifest` 并**静默完成**（写日志，不弹启动提示）。
     - **备份/重写失败降级**：若因配置目录只读或盘满导致备份或重写本身失败，回退维持 `unreadableManifest = true` 并上报 `.manifestUnreadable`（不伪装修复成功，且依靠 2.2 空载必放行依然不锁死退出）。

### 2.2 退出主权：空载免写盘必放行 + 剪贴板退出等待清理

- **空载判定**：`count == 0 && unadjudicatedCloses.isEmpty && !entries.contains(where: \.needsWrite)`。
- **空载放行契约**：
  - 跳过清单重写（消除 0 变更时无谓的 `mkstemp + rename` 磁盘 I/O，同时保证 `unreadableManifest == true` 或目录只读时绝不拦截退出或重启）；
  - **必须照常在主线程调用 `preparedForCommit()`（即 `ready()`）并执行 `attempt.admit()`**，确保 0 贴图下点击「重启应用 / 重置权限」照常创建并放行 `RestartWaiter`，且取消竞态语义不变。
- **剪贴板退出超时清理**：`cancelQuitClipboardDrain()` 除重置 `isDrainingClipboardForQuit` 外，同步移除本次退出登记的 quit waiter，不再把失效闭包滞留到发布结束（不破坏普通并发剪贴板读取 waiter）。

### 2.3 实阻确认逃生门：先回复取消、再全量盘点、一次性 `forceQuit`

- **绝不模态嵌套**：实阻发生时，`finish(false)` 先完成既有的状态回滚并调用 `quitReply(sender, false)` 结束本次退出尝试（保障现有 15+ 条 `delegate.quitReply` 单测零挂起、消除 AppKit termination-modal 嵌套与 10 秒超时冲突）。
- **系统关机/注销护栏**：在 `AirSnipAppDelegate` 监听 `NSWorkspace.willPowerOffNotification`（`deinit` 自动注销，零泄漏）；收到系统关机/注销通知时不弹阻塞确认框，仅给具体原因的非阻塞浮动提示。
- **全量未保全项盘点**：用户主动触发退出或重启受阻时，在下一轮主循环汇总盘点**全部**实时未保全项（避免串行检查漏报）：
  - 文件保存：失败的保存数（含已关闭贴图残留的 `.failed` 任务，提示可在菜单栏重选保存位置）与仍在进行的保存数；
  - 贴图历史：待保全的打开贴图数及未落盘关闭记录数（或清单暂不可读状态）；
  - 剪贴板：仍在写入剪贴板的发布状态。
- **统一 2 按钮确认弹窗（可注入 seam）**：
  - 通过可注入的 `confirmForceQuit` 回调呈现确认框（单测默认不弹 UI 且返回 `false` 保持原否决语义，专测可注入返回 `true` 覆盖强退/强重启）；
  - 安全默认按钮「取消」，破坏性次按钮「仍要退出」（由「重启应用 / 重置权限」发起时显示「仍要重启」）；防重入守卫避免叠加弹窗。
- **一次性 `forceQuit(restartArguments:)` 闭环**：
  - 用户确认后设置一次性强退标志，携带本次捕获的重启参数（不污染后续普通退出）：放弃全部未完成/失败的 `SaveOperations` 任务、释放剪贴板等待、执行 `pinManager.finishQuit(true)` 关闭所有贴图窗；
  - 若 `restartArguments != nil`，照常创建并放行 `RestartWaiter`（发信号失败时仍提示手动重开）；
  - 经既有 `supervisor.settleQuit`（≤500 ms）回收子进程后立即结束应用，零孤儿进程。

---

## 3. 性能与资源约束

- **热路径零开销**：截图、标注、长图、OCR、贴图显示与空闲常驻零代码侵入，0 新增线程/队列/定时器。
- **冷启动零退化**：正常清单走单一 `Manifest` 快路径，0 额外解码、0 额外写盘。
- **退出净减 I/O**：0 贴图退出跳过清单重写，减少 APFS 临时文件创建与元数据刷盘。
- **磁盘封顶**：仅异常时写入单文件 `config.pin-history.corrupt.json`（≤25 KB，覆写不增长）。
- **零泄漏**：`willPowerOff` 观察者随 `AirSnipAppDelegate` 释放；`forceQuit` 走 `settleQuit` 清理全部 helper 子进程。

---

## 4. 验收标准（AC）与完成定义（DoD）

- **AC-1（旧版与损坏清单静默自愈）**：`v1.0.5` 缺 `baseName` 清单、新旧混合清单、错类型 `effectiveLimit`、空对象 `{}`、截断损坏 JSON 均能自动备份为单文件 `config.pin-history.corrupt.json` 并静默重写纯净新版清单，保留合法 `effectiveLimit` 与新版记录，绝不删除磁盘原 PNG/TXT，不弹启动警告 Toast。
- **AC-2（瞬时 I/O 保护与独立文案）**：非解码读取错误（以权限无关的目录占位 `EISDIR` / 读取钩子验证）保留原清单不动、继续暂存 `unadjudicatedCloses`、恢复可读后完整对账；报错走独立 `.manifestUnreadable`，不再误报「无法保存可恢复贴图数」。备份/重写失败时正确回退 `unreadableManifest = true`。
- **AC-3（空载必放行含重启闭环）**：0 打开贴图且无待写/未裁定关闭记录时，无论清单不可读还是目录只读，`退出`、`重启应用` 与 `重置权限` 均直接放行，且重启路径照常创建并放行 `RestartWaiter`。
- **AC-4（实阻全量盘点与强退/强重启闭环）**：有真实未保全项（文件保存失败含已关贴图、贴图写盘失败/超时、剪贴板超时）时，先干净回复 `quitReply(false)` 并清理剪贴板 quit waiter，非系统关机时通过可注入确认 seam 列出全部实时受影响项；选「取消」保留现场，选「仍要退出 / 仍要重启」完整释放窗口/子进程并在重启路径拉起 `RestartWaiter`；系统关机时不弹阻塞框。
- **AC-5（零退化与三道隔离门禁）**：`python3 scripts/test-release-policy.py`、全量隔离 `swift test`、隔离 `sh scripts/test-app-smoke.sh` 全部 0 失败；既有测试除 2 条瞬时不可读夹具按 ADR 0010 迁移外零削弱；不修改 `/Applications/iSnip.app`、`Info.plist`、`CHANGELOG.md`、`GLOSSARY.md` 与 `Package.swift`。
- **DoD**：4 张垂直切片工单逐票 TDD 绿灯与原子提交、完成并行双轴代码复审（Standards + Spec）、通过三道隔离门禁并回填实测结果至 [ADR 0010](adr/0010-manifest-recovery-and-quit-sovereignty.md) 与工单状态。

---

## 5. 实测验证结果（2026-12-30）

- **提交链**：`af2b3a0` → `6d49a5d` → `eb11f8c` → `e150999` → `e7077ea`
- **双轴代码复审（Standards + Spec）**：已逐项修复 `isSystemPoweringOff` 取消复位、Prompt 代际防重复弹窗、`pendingForceQuit` 拒绝回调自动解武装、英文分号/提示本地化及 `ClosedPinHistory` 瞬时双计窗口，并补全 5 处生命周期模态激活与重入守卫。
- **三道隔离门禁**：
  1. `python3 scripts/test-release-policy.py`：`release-policy: ok (iSnip v1.0.18, build 44)`
  2. 全量隔离 `swift test`：`AirSnipCoreTests` 145 executed（8 skipped, 0 failures）+ `AirSnipAppTests` 489 executed（12 skipped, 0 failures）= **634 executed, 0 failures**
  3. 隔离 `sh scripts/test-app-smoke.sh`：`PackagedSmokeTests.testPackagedApp` 通过，`smoke-test: ok (iSnip v1.0.18)`
