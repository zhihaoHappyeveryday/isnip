# 截图遮罩：光标刷新与拖拽锁定规格

**实现完成，自动化回归与单屏临时 Release 的真实窗口夹具验证已通过。** 授权态的真实抓屏和真双屏仍需验证。本文以生产源码 `9e68753` 为基线；下文的基线实测和源码行号均对应修复前，验收矩阵描述修复后的行为。

## 问题与实测依据

普通截图遮罩已经可见、指针在可框选区域时，用户偶尔仍看到箭头，拖完才改变。问题不是截图态必须处处显示 `+`，而是**遮罩没有在取得交互时立即设置该位置和状态对应的光标**。

- [启动与聚焦](../Sources/AirSnipApp/CaptureOverlayController.swift#L227)只显示面板、请求 key 和设置 first responder；[画布初始化](../Sources/AirSnipApp/CaptureOverlayController.swift#L757)只采样鼠标位置与吸附候选，都没有主动更新系统指针。
- 新建选区的 [`mouseDown`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3220) 和 [`mouseDragged`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3410) 只进入拖动状态或改变选区。若这两个回调先于 AppKit 补刷，旧光标可一直留到 [`mouseUp`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3603) 主动重算。其他按下操作有零散设置，例如缩放箭头、移区握手，不能消除新建选区的空档。
- [同一个追踪区](../Sources/AirSnipApp/CaptureOverlayController.swift#L779)把 `.activeAlways` 与 `.cursorUpdate` 混用。按 [Apple 的追踪规则](https://developer.apple.com/documentation/appkit/nstrackingarea/options-swift.struct/activealways)，该组合不会由这块追踪区投递 `cursorUpdate(with:)`；它不阻止 AppKit 通过其他途径向画布投递该回调。项目重写了 [`cursorUpdate(with:)`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3089)，没有重写 `resetCursorRects()`。

### 修复前的运行态证据

在 macOS 27.0.1（26A434，arm64，单显示器）运行 `swift test --filter CaptureCursorTests`：**4 项通过、0 失败**。用 `startWithSnapshots` 显示真实 AppKit 遮罩，读取本进程 `NSCursor.current`；探针调用原始方法并记录前后值，没有合成 `cursorUpdate`。快速拖框用合成事件直接调用生产画布回调，验证的是事件顺序，不是人工鼠标一定能抢在 AppKit 之前。

| 基线用例 | 观测与结论 |
| --- | --- |
| [静止与焦点](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L10) | key 且 active：显示当下是 `arrow`，即使之前设的是 `iBeam`；不发 `mouseMoved`，等待约 80 ms 的观察窗口内收到无 `trackingArea` 的系统 `cursorUpdate`，把箭头改成 `crosshair`。`resetCursorRects` 前后仍是箭头，未观察到 `mouseMoved`。**「静止一定不会补刷」已证伪。** 让遮罩和 App 同时失去 key/active 后，80 ms 内没有补刷，仍是箭头；该轮重新按下后取回焦点，AppKit 在松手前已补刷。不能据此断言仅失去 key 就一定不刷。 |
| [快速拖框](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L46) | 在异步补刷前连续送入回调，显示、按下、拖动都是 `arrow`。在最后一次拖动形成的选区之外、但仍在画布内松手，立刻变 `crosshair`；在选区角松手是缩放箭头。证明的是松手才重算，不是松手必定用 `+`。未观察到 `iBeam` 原样留到松手。 |
| [状态栏菜单](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L84) | 打开真实原生 `NSStatusItem` 菜单，在菜单内选中生产「截图」项：打开菜单时已是箭头，随后按 `didEndTracking → willSendAction → didSendAction → 权限引导` 发生，指针未变。**在所测路径中，「截图先设 `+`、后被菜单收起盖回箭头」不成立**：菜单结束跟踪时截图 action 尚未开始。现有启动在 action 内调度异步任务，菜单分支先等 150 ms 再检查权限和抓屏。测试进程未获录屏权限，只验证到权限引导并取消；不将此当作授权后完整抓屏的实测。 |
| [选窗与工具栏](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L59) | 普通截图命中窗口吸附预览是 `crosshair`；直接选窗命中候选窗口和悬停工具栏按钮都是 `pointingHand`，后两者不是故障。 |

授权态的菜单完整抓屏与真双屏还需后续验证。当前证据也不承诺其他 macOS 版本会在相同时间补发回调。

## 覆盖范围

五个入口统一使用 `OverlayCanvasView` 的同一规则，不做入口专用的光标补丁：

| 入口 | 基线路径与入场规则 |
| --- | --- |
| 普通截图 | [`.normalCapture`](../Sources/AirSnipApp/AppMain.swift#L419) → `startWithSnapshots`；未选区为 `+`，普通吸附预览不改变它。菜单与全局快捷键同规则。 |
| 直接选窗 | [`.directWindowCapture`](../Sources/AirSnipApp/AppMain.swift#L422) → `startWithSnapshots`；未选区且命中候选窗口用指向手，否则 `+`。 |
| 长截图框选 | [`.directLongshotCapture`](../Sources/AirSnipApp/AppMain.swift#L425) → `startWithSnapshots`；框选沿用普通截图光标，保持原启动滚动条件。 |
| 独立标注 | [`startStandaloneImageEdit`](../Sources/AirSnipApp/CaptureOverlayController.swift#L307)；已有锁定选区，按当前位置解析，不强制 `+` 或启用新建选区。 |
| 贴图标注 | [`startPinAnnotation`](../Sources/AirSnipApp/CaptureOverlayController.swift#L247)；窗口化和全屏形态均保留锁定选区、窗口几何与原输入行为。 |

进入滚动阶段后，[LongshotOverlayController.swift](../Sources/AirSnipApp/LongshotOverlayController.swift#L193) 的框线、预览与控制栏不使用这套画布光标，保持不变。截图识字和截图翻译会复用共享画布，随之使用同一规则；不另改它们的选区、完成或输出流程。设置、快捷键、吸附几何、标注及输出语义都不在本次修改范围。

## 统一光标规则

### 入场、重新聚焦与追踪区

1. **适用条件。** 仅在本次会话仍有效、面板可见、指针位于本会话可交互画布且 `NSApp.isActive` 时，才允许画布主动设光标。App 不活跃时仍处理送达的移动、位置、吸附和悬停状态，但不调用自定义 `.set()` 抢其他 App 的指针。不为设置光标强制激活 App，不改变 `.nonactivatingPanel` 或已有的编辑器激活方式。单独失去 key 而 App 仍 active，不等于失去画布的光标资格。
2. **刷新时机。** 在显示面板、请求目标屏聚焦后立即解析一次；`refocus()` 即使目标面板原本已是 key 也一样。面板重新成为 key 时再按同一规则刷新；若成为 key 时 App 尚未 active，暂不设置，等本会话仍在且 App 实际变为 active 时重新解析。这里的「立即」指该次合资格的生命周期处理内完成，不等鼠标移动、AppKit 补刷或新加固定延时。
3. **目标画布。** 生命周期刷新时重新读 `NSEvent.mouseLocation`，由屏幕全局坐标转为目标面板窗口坐标，再转成翻转的画布坐标；使用当前修饰键。只让此刻鼠标实际所在的可见画布应用样式，不使用旧 `cursorPoint`、已聚焦列表的第一项或遍历各屏设光标。指针不在任何有效画布内则不设置；键盘焦点的后备选择不授予光标所有权。选窗用当前位置重算候选，沿用 `WindowSnapResolver` 和深度切换规则。鼠标跨到另一屏时，该屏可以更新光标，无须先点击使其成为 key。
4. **追踪区。** 将原区域拆成以下两块，owner 都是画布、范围随其 `visibleRect`，不重复注册。继续接受 AppKit 不附带追踪区的 `cursorUpdate`，但也要经同一所有权检查。不增加 `resetCursorRects` 或全屏静态光标矩形。

| 用途 | `NSTrackingArea.Options` | 行为 |
| --- | --- | --- |
| 移动与离开 | `[.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect]` | 即使 App 不 active 仍可追踪；离开只清旧悬停，不重读指针或选窗，不改变光标所有权。 |
| 光标更新 | `[.cursorUpdate, .activeInActiveApp, .inVisibleRect]` | App active 时启用，不要求该覆盖窗是 key；App inactive 时这块区域不派发更新。 |

### 谁设置、何时锁定

所有画布主动设置光标的入口汇合到同一处：**先检查是否可由画布控制，再选拖拽光标，最后才按悬停解析。** 已由原生编辑器、系统菜单或对话框接管的交互不由画布设置光标。文字 `NSTextView` 与序号 `NSTextField` 的 field editor 保有原生 I-beam、文字选取和输入法交互；不以画布的 `mouseUp`、`cursorUpdate` 或聚焦刷新覆盖它们。指针离开原生编辑控件、由画布（含现有命中路由的工具按钮）接手时，仍按画布规则解析。

在 `mouseDown` 确认并写入本次 `dragOp` 后即应用表中光标；`mouseDragged` 不按经过的位置重新选悬停样式。AppKit 的 `cursorUpdate`、移动、修饰键及 Space 更新同样走拖拽优先级，不得绕开它直接调用 `.set()`。只要起拖画布仍拥有本次拖动，经过工具栏、边框或另一屏的遮罩时仍沿用这次拖动的光标，其他屏不能用自己的悬停规则抢占；不会因此改变选区所属屏或原有拖动几何。失去主动设置资格时仍不抢光标。

| [`DragOperation`](../Sources/AirSnipApp/CaptureOverlayController.swift#L626) | 锁定光标 |
| --- | --- |
| `.creatingSelection`、`.drawingNewAnnotation` | `crosshair`。直接选窗按下进入 `.creatingSelection` 即锁定 `+`，越过拖动阈值后继续；阈值（选窗 5 pt，其余 3 pt）与未拖动时的点选逻辑不变。开始绘制编号也是此状态，不等同于双击编号进入文本编辑。 |
| `.movingSelection`、`.movingObject` | `closedHand`，包括从无工具区域、Space、选中标注边框或 Ctrl/Cmd 发起的既有移动入口。 |
| `.resizingSelection`、`.resizingObject` | 仍用 `DirectionalResizeCursor.cursor(for:)`，方向按本次拖拽关联的手柄，而不是指针途经的手柄。 |
| `.adjustingCornerRadius`、`.adjustingCurveControl` | `pointingHand`。 |
| `.adjustingColorSV`、`.adjustingColorHue` | `crosshair`，沿用色板调节区的指针。 |
| `.pressingToolbarItem` | `pointingHand`；拖出按钮仍锁定至松手，但保持原有拖出取消点击规则。 |
| `.none` | 不锁定，按下节解析。 |

### 松手与悬停

先完成当前交互、清除拖拽态，再用松手位置和最终状态重算；不用等待下一次移动。覆盖仍然留在画布的提前返回分支，例如点选窗口发起异步抓图、选区太小被清空、工具栏操作；异步点选成功换成锁定选区时，再按当时鼠标位置重算。直接长截图、OCR、输出或取消等关掉遮罩的分支不在退出后写光标。只要仍由画布控制，保持 [原 `updateCursor`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3093) 的首条命中优先级：

| 顺序 | 条件 | 光标 |
| ---: | --- | --- |
| 1 | 命中工具栏可点击项（不是栏背景） | `pointingHand` |
| 2 | 在色板内 | 快速色块是 `pointingHand`；色板其余区域是 `crosshair` |
| 3 | 没有选区 | 专门的选窗模式且命中窗口候选是 `pointingHand`；其余（含普通吸附）是 `crosshair` |
| 4 | 有选区且 Space 按住 | `openHand` |
| 5 | 没在编文字且有选中标注 | 依次测试标注缩放手柄（对应缩放箭头）、圆角控制点（`pointingHand`）、曲线控制点（`pointingHand`）、标注边框（`openHand`）；都未命中才继续 |
| 6 | Ctrl 或 Cmd 按住，命中最上层标注 | `openHand` |
| 7 | 选区未锁且命中缩放手柄或边缘 | 对应缩放箭头；沿用 `hitSelectionResizeHandle` 的命中规则，可放文字处不判作这类手柄 |
| 8 | 无激活工具、在选区内，且命中标注或选区可移动（未锁） | `openHand` |
| 9 | 可放置文字（文字工具已选中且点在选区内） | `iBeam`；这是画布的放置提示，与原生文字编辑器接管不同 |
| 10 | 其余情况 | `crosshair` |

### 退场

保留 [`closeAllWindows`](../Sources/AirSnipApp/CaptureOverlayController.swift#L479) 的 `orderOut` 和会话清理。完成、保存成功、复制、贴图、转入滚动长截图、取消等退场后，均交还 AppKit 和下层应用，不调用 `arrow.set()` 或引入光标 `push`/`pop`。保存对话框取消而重新显示遮罩时，只在当前满足主动设置条件的画布重算，不逐屏设光标。旧会话的焦点通知或迟到回调不能改写新会话的光标。

## 下一阶段改动清单

- [CaptureOverlayController.swift：会话启动与重聚焦](../Sources/AirSnipApp/CaptureOverlayController.swift#L223)、[面板和聚焦](../Sources/AirSnipApp/CaptureOverlayController.swift#L515)：共用目标画布选择和主动刷新，挂接重新成为 key、App 恢复 active 的生命周期。会话退出后不再处理其光标刷新。
- [追踪区](../Sources/AirSnipApp/CaptureOverlayController.swift#L779)和[光标解析](../Sources/AirSnipApp/CaptureOverlayController.swift#L3089)：按上表拆分，保留既有候选窗、命中测试和自定义缩放图，统一所有权检查、拖拽锁定和悬停分派。
- [拖拽枚举](../Sources/AirSnipApp/CaptureOverlayController.swift#L626)、[按下](../Sources/AirSnipApp/CaptureOverlayController.swift#L3158)、[拖动](../Sources/AirSnipApp/CaptureOverlayController.swift#L3379)、[松手](../Sources/AirSnipApp/CaptureOverlayController.swift#L3529) 与 [键盘更新](../Sources/AirSnipApp/CaptureOverlayController.swift#L3682)：消除分散的光标设置，统一走状态解析。操作完成或回调提前返回后要么重算、要么明确交还系统；不能残留拖拽态。
- [内联文字](../Sources/AirSnipApp/CaptureOverlayController.swift#L4048)、[序号](../Sources/AirSnipApp/CaptureOverlayController.swift#L4085)、[点选完成](../Sources/AirSnipApp/CaptureOverlayController.swift#L4249) 和 [保存取消恢复](../Sources/AirSnipApp/CaptureOverlayController.swift#L427)：接入上述所有权和退出分支，不改输入与业务回调。[`startScreenCaptureOverlay`](../Sources/AirSnipApp/AppMain.swift#L558) 的菜单等待、权限与异步抓屏时序不改。
- 将 [CaptureCursorTests.swift](../Tests/AirSnipAppTests/CaptureCursorTests.swift) 的现状刻画转成下列验收，不保留「首帧应是旧箭头」或「必须等到松手才刷新」的断言。若干净工作树没有这份现状测试，在相同路径按本矩阵建立。核心夹具用例不依赖原测试日志或系统录屏授权。

## 回归验收矩阵

自动化使用屏幕快照夹具或原有独立标注/贴图标注入口。测试使用独立命名的 `NSPasteboard` 和临时配置，不写 `NSPasteboard.general` 或用户配置；用 `defer` 关闭会话窗口、恢复先前指针、撤除探针及临时状态。断言同步光标的用例不通过 sleep、送 `mouseMoved` 或等待 AppKit 补刷来变绿；约 80 ms 只是旧版观察窗口，不是性能门槛。对被系统接管的情况，验证画布没有强行设置，不以其他 App 最终显示的样式作为自动化断言。

| 场景 | 通过条件 |
| --- | --- |
| **自动：站定入场，五个入口** | 从 `arrow`、`iBeam` 各起一次；窗口显示、聚焦且 App active，未送移动事件时，立即得到该入口按悬停表应有的光标。覆盖普通截图吸附与直接选窗命中/未命中、长截图框选及两种锁定选区；贴图标注包括窗口化/全屏。 |
| **自动：焦点与追踪分派** | 确认两块追踪区选项各自正确；`refocus()`（含已是 key）与重新变 key，按当前有效画布位置立即重算。App inactive 时不由画布主动设光标，收到移动仍能更新位置或候选；恢复 active 后不待移动即按所在位置重算。App 仍 active、仅非 key 的目标画布不被排除。 |
| **自动：快速拖框与直接选窗** | 不送 `mouseMoved`，进入创建状态即为 `+`，拖动一直为 `+`；选窗拖过阈值不跳回手形，未拖动的点选仍正常。在画布内且避开选区、缩放边缘和工具按钮松手是 `+`；在框角松手是缩放箭头，在无工具的可移区内松手是张手。小选区丢弃按未选区解析。 |
| **自动：拖动映射全覆盖** | 表中的每种非 `.none` 状态，从按下到拖动均是对应样式；覆盖手柄方向、圆角/曲线、色板和工具按钮。经过工具栏或选区边缘时，收到 `cursorUpdate`、Space 或修饰键变化也不切换成悬停样式。松手解除锁定，拖出工具按钮仍不触发动作。 |
| **自动：悬停与原生输入** | 覆盖悬停表各分支及重叠点的优先级（例如标注手柄与选区手柄重叠）。文字工具可放字处是 I-beam；真正的文字/序号输入由原生控件接手，画布回调不覆盖。提交或取消编辑、回到画布后按新状态解析。 |
| **自动：收尾与重入** | 完成、取消、转滚动阶段正常隐藏，退出后不强制设置箭头；保存取消返回遮罩可按焦点规则刷新。旧会话退出再开启后，旧回调不得覆写新会话指针。原生菜单验证结束跟踪在截图 action 之前；未授权只走可关闭的权限引导，不把它算作完整抓屏。 |
| **授权态人工：真实菜单与快捷键** | 在隔离测试环境、有录屏权限的测试产物上，用状态栏菜单和全局快捷键各进入普通截图，鼠标保持不动。菜单结束后真正显示的遮罩在合资格时即为正确光标；快速拖框不留旧箭头，完成或取消后原 App 恢复自己的指针。在权限不足时记录未验证，不以改用户权限或覆盖安装作替代。 |
| **人工：真双屏与其他 App** | 分别在主/副屏、文本框或链接上触发；只有鼠标所在屏的遮罩应用正确指针。跨屏悬停当次更新，跨屏拖动不被另一屏的悬停样式覆盖；重新聚焦及失焦后返回不待鼠标移动即可在合资格时刷新。非激活时不抢其他 App 的 I-beam/手形，退出交还系统。记录显示器布局与结果；模拟两窗不能替代真双屏。 |

下一阶段先运行 `swift test --filter CaptureCursorTests`，再运行全量 `swift test`，报告结果及仍未覆盖的手工项。不要自动 commit 或 push，不运行覆盖安装脚本，不替换用户已安装的 iSnip，也不改用户配置。本阶段不修改源码、测试或任何非文档文件。

## 清框与撤回后的光标

恢复按下前的框选／选窗方式，立即按当前指针更新候选与光标。清除旧工具栏和手柄的命中区；若恢复原框，按原框重建命中区，不等下一次移动。

---

## WindowServer 首帧脱同步与缓存同步（macOS 27.2 实证补录）

**执行清单**：[docs/cursor-windowserver-sync/README.md](cursor-windowserver-sync/README.md)

### 根因实证（macOS 27.2，arm64，`LSUIElement = true` 真实 `.app` 探针）

- 冷启动后台菜单栏进程弹出 `.nonactivatingPanel` 时，`makeKeyAndOrderFront(nil)` 会使进程内 `NSApp.isActive` 立即变为 `true`，但 WindowServer 前台应用仍为原 App（`NSRunningApplication.current.isActive == false`）。
- 在 `t = 0` 同步刷新光标时，新遮罩尚未完成 WindowServer 合成上屏（`NSWindow.windowNumber(at:belowWindowWithWindowNumber: 0) != panel.windowNumber`），WindowServer 静默丢弃 `NSCursor.crosshair.set()`，屏幕保留原箭头；而 AppKit 本地缓存 `NSCursor.current` 已被写成 `.crosshair`。
- 实测冷启动全屏不透明遮罩第 1 次 `cursorUpdate` 在 `77.1 ms`（`isTop = false`），第 2 次直到 `112.4 ms` 才 `isTop = true`；副屏非 key 遮罩在 120 ms 内收到 `0` 次 `cursorUpdate`；`ToastHUD`（`ignoresMouseEvents = true`）会被 `windowNumber(at:)` 原生跳过；窗口化贴图遮罩（`isOpaque = false` + `CALayer`）行为与全屏一致。
- 由于 `OverlayCanvasView.cursorUpdate`、移动与拖框均继续请求 `.crosshair`，AppKit 命中 `cursor === NSCursor.current` 短路而不向 WindowServer 重发 IPC，导致光标一直锁死在箭头，直到松手命中其他光标（如缩放箭头）才破除缓存。同样地，跨会话按 `Esc` 退出后再按 `F1` 重进时，进程内残存的 `.crosshair` 缓存也会导致同源死锁。

### 同步规则（不抢焦点、零私有 API）

1. **公开提交权判定**：通过 `NSRunningApplication.current.isActive || NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == panel.windowNumber` 判定当前是否拥有 WindowServer 光标提交权（复用单次采样得到的 `screenPoint`，不重复采样 `NSEvent.mouseLocation`）。
2. **三处统一置位脱同步**：新会话初始化、`applyCursor` 写入时无提交权、以及 `appDidResignActive` / 菜单跟踪结束 / 保存取消重显遮罩时，置位 `cursorNeedsWindowServerSync = true`。
3. **一次性破缓存**：一旦满足 `ownsPointer && NSApp.isActive` 且拿到 WindowServer 提交权，清零 `cursorNeedsWindowServerSync` 并取消兜底；若此前脱同步且 `cursor === NSCursor.current`，一次性先设一个不同光标（`cursor === .arrow ? .crosshair : .arrow`）再设回 `cursor` 破除 AppKit 短路，否则直接正常 `cursor.set()`（零多余写入、零闪烁）。
4. **有界短兜底**：脱同步状态下挂接 `30 → 80 → 160 → 300 ms`（最多 4 拍）一次性退避检查，且兜底回调走 `updateHover: false`（零窗口扫描与放大镜重绘）；拿到提交权同步完成或会话关闭/退出时立即取消，300 ms 后自动停止绝不常驻轮询。

### 验收标准（AC）与完成定义（DoD）

- **AC-1 冷启动静止即变 `+`**：冷启动后台态按截图且不移动鼠标，窗口合成上屏后自动把屏幕真实光标（`NSCursor.currentSystem`）同步为 `crosshair`，不再锁死箭头，且不抢占原前台 App 焦点。
- **AC-2 跨会话与副屏同治**：`Esc` 退出后再重进截图（进程内残存 `.crosshair` 缓存）、切 App/菜单返回、以及副屏非 key 面板（`cursorUpdate = 0`）均在有界窗口内自动同步为正确光标。
- **AC-3 零副作用与零回归**：仅在脱同步且 `cursor === NSCursor.current` 时破一次缓存，正常移动零多余写入、零闪烁且不再重复查询 WindowServer；提交权判定复用单次 `pointerLocation` 采样，兜底回调不触发窗口扫描与放大镜重绘；会话退出立即取消兜底（退场后 0 写入）；不抢原生输入框/菜单/弹窗/其他 App 光标。
- **DoD**：`CaptureCursorTests` 新增确定性单测全绿、真实 `LSUIElement` `.app` 屏幕光标实证通过、双轴 `code-review` 无阻塞、三道隔离门禁（`test-release-policy.py`、全量 `swift test`、`test-app-smoke.sh`）全绿并产出深度签名包 `v1.0.18-beta-5`。

### 修复后实测回填（macOS 27.2，arm64，提交 `662b3ba`）

- **真实 `LSUIElement = true` `.app` 窗口实测**（直接链接生产 `AirSnipApp` `CaptureSessionCoordinator`，后台 `open -g -n` 启动，全程不移动鼠标、不激活前台）：
  - **冷启动首帧（S1）**：`t = +38 ms` `isTop = false`、`NSCursor.currentSystem = arrow [28×40]`、`local = crosshair`；窗口上屏（`isTop = true`）后在 **`t = +132 ms`** 自动将屏幕真实光标 `NSCursor.currentSystem` 同步为 **`crosshair [24×24]`**，`runActive` 全程 `false`、`frontmostApplication` 全程保持 `com.google.antigravity`（未抢焦点）。
  - **跨会话重进（S2）**：关闭 S1 后进程内 `NSCursor.current` 仍残存 `crosshair [24×24]` 而系统已恢复 `arrow [28×40]`；直接起 S2 后在 **`t = +99 ms`** 自动破除缓存，将 `NSCursor.currentSystem` 同步为 **`crosshair [24×24]`**，且未抢焦点。
- **双轴 `code-review` 修正**：同步完成后稳态 `mouseMoved`/`mouseDragged` 走快路径跳过 `NSWindow.windowNumber(at:)` WindowServer IPC；拆分单调递增 `token` 与 4 拍退避计数；跟踪菜单关闭时主动同步并忽略未追踪菜单；兜底 `updateHover: false` 不再清除悬停态且能跨过单拍短暂 `!ownsPointer`。
- **三道隔离门禁与签名包**：`test-release-policy.py` (`release-policy: ok`)、全量隔离 `swift test`（`AirSnipCoreTests` `146` + `AirSnipAppTests` `481` = **627 项，0 失败**）、隔离 `test-app-smoke.sh`（`smoke-test: ok`）；深度签名包 `v1.0.18-beta-5`（`arm64` + `amd64`）通过 `codesign --verify --deep --strict`。
