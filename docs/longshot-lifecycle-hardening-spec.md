# 长截图：画布重置与会话收尾加固规格

**已实施：全量 132 项测试、临时 Release 严格签名校验及端到端冒烟均通过。** 以聚合分支 `v1.0.10`（`9e6875303ce5521a044232ed9977e820110540ec`）为行为基线，本文源码链接仍定位基线。已在本机 AppKit 窗口中用可控帧验证暂停时确认当前步、续接、同步退场、拒绝迟到结果与单次发布。临时包没有录屏权限，未验证真实外部页面的系统取帧及滚动恢复。

## 问题与不变约定

- 拼过图的画布再次 `seed`，旧正文、固定栏和撤销记录没有清全。[立即导出](../Sources/AirSnipCore/LongshotEngine.swift#L2013)会把旧正文与新首帧拼在一起，却仍申报新首帧的高度，触发[像素缓冲区的长度检查](../Sources/AirSnipCore/ImageCodecs.swift#L99)。
- 长截图结束时，取消任务和注销监听不能撤回已经排队的事件，也不保证系统取帧立即返回。基线的 `isFinalizing` 已阻止重复导出，但还需要封住重新启动、迟到回调和面板持有的内容引用。
- **只做增量加固，不替换现有优化。** [页面长截图重设计](longshot-redesign-spec.md)保留：带 `context` 的覆盖范围拼接、回访去重、撤销回填、固定栏与严格限高；原地补抓、回退缩步、可信页尾确认与额外补尾；核实原选区起点后至多自动重截一次，且仍新建画布；暂停允许已发出的当前步做完确认，失败保留可导出的连续结果。
- 保留 [v1.0.10 同步单次发布](clipboard-image-publication-spec.md)：先退场，复制同步发布一次且无后台改写。长截图保存先复制一次，再保存或选保存位置；取消保存不撤销复制、不弹「已复制」，也不弹「已保存」。保存成功只按设置弹「已保存」；单独复制仍按设置弹「已复制」。不改输出比例、剪贴板压缩或文件压缩策略。

## 1. 画布重新初始化

在 [LongshotCanvas 两个 `seed` 重载（1268–1293）](../Sources/AirSnipCore/LongshotEngine.swift#L1268)共用完整重置。先保留现有宽高检查，通过后清旧状态，再装入新首帧和签名。带 `context` 的重载随后装入本次上下文，并按现有规则建立零位移检查点；无 `context` 的重载不保留旧上下文。保持 `width`、`frameHeight`、`params`、`maxHeight` 不变。

| 可变状态 | 重新 `seed` 后 | 基线与本次差量 |
| --- | --- | --- |
| `firstFrame`、`prevFrame`；`firstSignatures`、`prevSignatures` | 新首帧字节；新首帧签名 | 沿用现有覆盖 |
| `previousContext`、`contextBody`；`checkpoints` | `nil`；`[]`，带上下文的重载再装入自己的值 | 沿用现有清理 |
| `currentOffset`、`earliestOffset`、`furthestOffset` | `0` | 沿用现有归零 |
| `lockedActiveBins`、`leftSidebarFill`；`contextSidebarFills` | `nil`；`[]` | 沿用现有清理 |
| `headerBytes`、`footerBytes`；`headerHeight`、`footerHeight` | `[]`；`0` | 补齐固定栏清理 |
| `topRowsData`、`bottomRowsData`；`topRowCount`、`bottomRowCount` | `[]`；`0` | 补齐上下两段正文清理 |
| `visibleTailRows` | `0` | 旧版只用 `discardVisibleTail()` 单独扣除尾行；重新初始化时连同正文一起清零，不再对已清空的缓存扣行 |
| `segments`；`unstitchedOffset` | `[]`；`nil` | 补齐撤销段和失配位移清理 |

[占位图换真实首帧](../Sources/AirSnipApp/LongshotOverlayController.swift#L424)以及[首屏未移动时刷新首帧](../Sources/AirSnipCore/LongshotEngine.swift#L1513)仍走原调用。普通 `push` 和 `.revisited` 不新增重置；[自动重截](../Sources/AirSnipApp/LongshotOverlayController.swift#L724)照旧找回起点并创建新实例（745–755）。不修改拼接切片、刷新尾部或限高算法；上限低于首帧时仍严格裁首帧，最后一步只拼剩余预算。

## 2. 会话生命周期与退场顺序

[LongshotSessionController](../Sources/AirSnipApp/LongshotOverlayController.swift#L20) 在 `@MainActor` 上用一个私有状态替代 `isFinalizing`。这是会话的生死状态，不另造翻页状态机；`isAutoScrolling`、`pendingScroll` 和现有恢复规则继续管理运行模式。

| 状态 | 进入与允许的行为 |
| --- | --- |
| **就绪** | 初始化后尚未启动。`start()` 只可进入运行一次；保留现有不调用 `start()` 就直接输出或取消的用法。 |
| **运行中** | 创建面板和监听前先进入此态；包括等首帧、自动、手动和暂停。[空格暂停](../Sources/AirSnipApp/LongshotOverlayController.swift#L134)遇到已发出的 `pendingScroll` 只停后续翻页，不取消这次确认；[当前步确认后](../Sources/AirSnipApp/LongshotOverlayController.swift#L539)清除待处理步，保留已拼像素和面板。 |
| **收尾中** | 从就绪或运行中接受第一次保存、复制、标注、OCR、取消或直接清理时，同一主线程调用内先占住此态。若 `borderWindow != nil && targetWindow != nil && !hasLiveFrame`，导出保持[提示等待首帧](../Sources/AirSnipApp/LongshotOverlayController.swift#L923)，不占终止状态；取消不受首帧条件限制。 |
| **已终止** | 清理完、若要输出则图像已选定；在调用外部回调之前进入此态。收尾中与已终止均拒绝其余用户动作和异步结果，不允许回到运行中。 |

**一条同步退场路径。** [`finalizeSessionAndExport`、各输出入口与 `cancel`（923–970）](../Sources/AirSnipApp/LongshotOverlayController.swift#L923)共用终止入口，[直接 `stopAndCleanup()`](../Sources/AirSnipApp/LongshotOverlayController.swift#L118)同样幂等，但不额外发取消回调。按下列顺序收尾：

1. 检查资格并占住「收尾中」。把本次需要的输出回调、导出失败时需要的 `onCancel` 和输出参数保存到局部变量，再解除会话持有的 `onFinishCopy`、`onFinishSave`、`onFinishEdit`、`onFinishOCR`、`onCancel`、`onSpeedChanged` 引用。最后调用保存下来的回调，不再从已清空的属性读取。
2. 取消并摘掉取帧任务，清除 `pendingScroll` 和手动滚动截止状态；只注销本会话实际安装的 Carbon 热键和本地/全局事件监听，释放监听闭包。未安装监听的就绪态输出不能清掉别的会话的注册。无需等待取消确认。
3. [边框、可选预览、控制栏（193–294）](../Sources/AirSnipApp/LongshotOverlayController.swift#L193)都由 ARC 管理，创建时显式设置 `isReleasedWhenClosed = false`。主线程收尾时用局部强引用持有存在的面板，清空控制器的面板属性；先让三个面板都忽略鼠标，再逐个 `close()` 并设 `contentView = nil`。这样旧控制栏不能再接收输入，预览和控制栏的 SwiftUI hosting view 也不会经面板留住控制器。不强设全局箭头。
4. 保存、复制、标注、OCR 只取[当前已确认画布](../Sources/AirSnipApp/LongshotOverlayController.swift#L916)，沿用基线允许的占位图和导出失败处理，不等尚未确认的一步，不补抓最后一帧，也不加上游的 1.5 秒等待。切到「已终止」，再同步交付至多一个回调。会话取消不导出、不复制，只调用取消回调；直接清理不发输出或取消回调。即使外部保存面板处理了嵌套事件，旧会话也不能重入。

### 迟到事件与任务守卫

| 基线落点 | 下一阶段要求 |
| --- | --- |
| [启动、暂停、继续、调速、权限（108–191）](../Sources/AirSnipApp/LongshotOverlayController.swift#L108)，[撤销（900–906）](../Sources/AirSnipApp/LongshotOverlayController.swift#L900) | 启动只从就绪进入运行；翻页、暂停、调速、授权和撤销只在运行中有效。控制栏继续调用现有入口，不在按钮另加防抖或状态。 |
| [Carbon、本地/全局键盘、滚轮（322–405）](../Sources/AirSnipApp/LongshotOverlayController.swift#L322) | 在实际执行动作时检查运行态，包括排队回到主线程以后。失效的本地键盘处理返回 `false`，不吞键。Carbon [出队后才找当前 handler](../Sources/AirSnipApp/SystemServices.swift#L969)，所以同一进程内每次会话使用不复用的注册 ID，再映射回逻辑按键；只处理本批 IDs，并保留键盘回退对已成功注册逻辑键的去重。旧会话的 Enter 不能误存下一会话。 |
| [启动任务、首帧和错误回调（408–499）](../Sources/AirSnipApp/LongshotOverlayController.swift#L408) | 建任务前、睡眠醒来后、建源或取帧返回后，在改变权限提示、移动指针、缓存采集源或提交首帧前检查。成功、空帧和错误都先判是否仍运行且任务未取消，再决定接收或分类；迟到结果直接退出，不当作失配、不重试、不改提示。 |
| [滚动、补抓与补尾（501–659）](../Sources/AirSnipApp/LongshotOverlayController.swift#L501) | 等待锚点、补抓和观察完成后，在发滚轮、接受帧、推进 `pendingScroll`、清循环句柄前检查。旧任务不能清掉新任务句柄。**是否能接收当前步由运行态及任务有效性决定，不能用 `isAutoScrolling` 拦帧。** 发下一步仍遵循原有翻页开关。 |
| [回退、重截、继续、手动轮询（700–829）](../Sources/AirSnipApp/LongshotOverlayController.swift#L700) | AX 恢复、定位首帧、续接取帧和手动轮询醒来后，先检查，再滚动、移动指针、换画布、写提示或重启循环。保证同步的 `reconnect`、`processFrame` 从已检查的调用点进入，不改变它们的匹配规则。 |
| [建源（36–61）](../Sources/AirSnipApp/LongshotCaptureSource.swift#L36)、[锚点及系统取帧（178–209）](../Sources/AirSnipApp/LongshotCaptureSource.swift#L178) | 补协作式取消检查：每次挂起返回后，在发起后续系统查询或提交采集状态前检查任务。沿用 [AX 恢复的取消转发](../Sources/AirSnipApp/LongshotCaptureSource.swift#L234)，不把会话状态复制到采集源。已经发给系统的滚轮、AX 和截图请求不能撤回；即使晚归也不能再触发会话动作。 |

## 下一阶段改动清单

- 修改 [LongshotEngine.swift](../Sources/AirSnipCore/LongshotEngine.swift)、[LongshotOverlayController.swift](../Sources/AirSnipApp/LongshotOverlayController.swift) 和 [LongshotCaptureSource.swift](../Sources/AirSnipApp/LongshotCaptureSource.swift) 的上述落点；在 [AirSnipCoreTests.swift](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift) 补画布回归，在 `Tests/AirSnipAppTests/LongshotLifecycleTests.swift` 补会话回归。[AppMain 的输出接线（795–821）](../Sources/AirSnipApp/AppMain.swift#L795)与通用剪贴板发布不改。
- **普通截图隔离。** [CaptureOverlayController.swift](../Sources/AirSnipApp/CaptureOverlayController.swift) 的关窗与光标不在本规格范围。并行光标修复已覆盖遮罩可见性与迟到回调防护；后续统一收尾时只对正式提交做差量复核，不在本次再改一遍，也不修改 `docs/capture-overlay-cursor-spec.md`。实施不依赖并行会话的未提交文件。

### 挂起取帧的测试注入缝

只增加内部 `FrameReader` 注入：`@MainActor (_ measuringOffset: Bool) async throws -> LongshotCaptureSource.Frame`。生产仍执行既有录屏权限检查、建源和 `source.capture(measuringOffset:)`；测试从内部初始化入口交付 reader，跳过真实权限检查与建源。首帧和手动取帧复用同一个接收与取消检查；真实自动翻页仍用现有采集源和滚动能力。不要模拟整个会话循环，也不为测试新增公开开关。

用真实 `start()`、`targetWindow: nil`、关闭自动翻页，先有可按基线导出的占位画布 A。假 reader 用 continuation 挂住下一次请求，报告「已挂起」后才触发保存或取消，且假 reader **不会因任务取消自行返回**。在终止前留存原循环句柄和三个面板引用，选择留得下预览窗的选区。在终止回调里验证面板已经退场，并尝试重入；回调返回后也重复触发保存、取消、启动或继续。

按「保存 / 取消」×「返回同尺寸不同像素的 B / 抛取帧错误」运行四个独立用例；每个用例只完成一次挂起请求。放回结果后等原循环任务退出，再断言无额外请求和状态变化，不以固定 sleep 猜时序。失败时也要释放 continuation 与面板；超时只用于报告测试挂住。

## 回归验收矩阵

| 场景 | 通过条件 |
| --- | --- |
| **双 `seed` 重载：立即导出** | 用 [上下文夹具（244–336）](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L244)和[双向固定栏夹具（594–648）](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L594)先拼 A，覆盖前插、后拼和旧撤销段；上下文用例覆盖旧补尾和记录了位移的失配。以同宽高、不同像素且低于限高的 B 再次 `seed` 后，导出逐字节等于 B 首帧，缩略图可生成，旧固定栏高度、位移、分段数清零，`unstitchedOffset == nil`，`canUndo` 和 `undoLast()` 均为 false。 |
| **双 `seed` 重载：继续拼接** | 对复用和新建的同参数画布喂入相同的 B 首帧及下一张已知位移帧。两者追加结果、高度、导出像素一致，不得剩下 A 的正文或底栏。保留[部分追加及首帧严格限高（432–447）](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L432)。 |
| **挂起时保存 / 取消** | B 尚未回来时，保存已同步完成一次回调、输出 A；取消恰好一次取消回调、无图像输出。回调前所属面板不可见、忽略鼠标、无 `contentView`。在回调排队或重入、B 晚归成功或抛错后，仍无第二次输出、提示或画布变化、新取帧或新面板。假输出只记录次数和像素，不写剪贴板。 |
| **跨会话的排队按键** | 注销旧会话并生成下一会话的注册批次后，旧 `Enter` 注册 ID 不能映射到新会话的保存动作；新 ID 仍正常映射。对映射验证，不依赖系统真实投递热键。 |
| **暂停、继续与首帧门槛** | 有 `pendingScroll` 时暂停，当前步仍能确认并入图，不能发下一步；面板保留，继续验证当前位置。已知目标但首帧未就绪时尝试输出，仅提示等待并仍能继续接收首帧或取消。真正终止不再接受任何当前步结果。 |
| **既有长截图行为** | 带 `context` 回访不重复、撤销后补齐缺行；补抓成功不多滚一屏，失败仍按规则回退和缩步，可信页尾与补尾区分于普通停顿；自动重截从原选区起点新建画布且最多一次。 |
| **同步单次发布与 Toast** | 保留 [`ClipboardActionTests`（114–149）](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L114)：长截图复制或保存成功发布时独立命名板的 `changeCount` 恰好 +1；保存对话框取消后仍是同一份图，且无「已复制」或「已保存」。保存成功只有按设置显示的「已保存」。不写 `NSPasteboard.general`；普通文件保存仍不顺带复制。 |

实施阶段先跑相关核心及应用回归，再跑全量 `swift test`。挂起帧用例无需录屏权限、真实滚轮、系统剪贴板或用户配置；它验证退场和异步时序，不替代真实页面的滚动验收。
