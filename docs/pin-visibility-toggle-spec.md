# 桌面贴图一键「隐藏全部 / 显示全部」定稿规格

**状态：两轮访谈后已与用户确认定稿，待实施（目标合入 `v1.0.12`）。**

## 1. 目标与状态

临时让桌面贴图一起让开，用户可以继续操作后方软件，再找回同一批贴图。只改变显示状态：不改单张置顶属性，不关窗，不写入关闭历史，不腾出同屏上限名额。保留原窗口实例、位置、大小、缩放、透明度、边框与鼠标穿透；位置仅在屏幕拓扑变化且原位置不可用时按 §2 处理。隐藏不承诺释放图像内存。

以 `PinManager` 的存活贴图为准：`X` 是存活总数，`N` 是**用户主动临时隐藏**的张数，`X − N` 是可见组的张数。用稳定身份记住隐藏集合，不按数组下标识别贴图。标注临时让位、被其他窗口遮挡、切换 Space 等不改变用户隐藏态；不可用 `NSWindow.isVisible` 推断这个状态。

| 状态 | 触发「隐藏/显示全部贴图」全局快捷键 | 系统菜单栏显隐入口 |
| --- | --- | --- |
| 无贴图（X = 0） | 无操作，不进入空隐藏态、不提示错误 | 两项均不显示 |
| 全可见（X > 0，N = 0） | 全部隐藏 | 仅「隐藏全部贴图」 |
| 混合（0 < N < X） | **先全部隐藏**，不弹出旧图 | 「隐藏全部贴图」和「显示全部贴图（N 张）」 |
| 全隐藏（X = N > 0） | 全部恢复显示 | 仅「显示全部贴图（N 张）」 |

菜单的两个动作各自执行字面含义，不走 Toggle 猜方向。「隐藏全部」把尚未隐藏的贴图纳入已隐藏集合；「显示全部」只让已隐藏的窗口重新显示，不重建贴图，也不读取关闭历史。

## 2. 新贴图、异步恢复与窗口顺序

- **清场后主动新贴。** 截图点「贴图」、`F3` 贴剪贴板、`F3` 恢复单张历史，通过既有准入后都只显示这张新图。旧图继续隐藏，状态自然变为混合；保留 `F3` 的剪贴板优先、去重和单张历史恢复语义。
- **清场前的慢 `F3`。** 以用户发起 `F3` 的时刻为准，不以入队、解码结束或回到主线程的时刻为准。每次实际清场使更早发起、尚未被接纳的历史恢复过期；在接纳并打开窗口前复核，拒绝过期结果，**不弹窗、不消耗该历史条目**。清场前已接纳的贴图随其他贴图一起隐藏；清场后重新按 `F3` 则按正常流程处理。无贴图、活跃会话拦截等无操作不算一次清场。
- **按真实顺序恢复。** 隐藏前读取当前贴图之间实际的前后叠放顺序，以贴图身份保存。不能按 `PinManager.windows` 的创建顺序推断，也不能复用会滤掉浮动贴图的截图选窗列表。再次清场时，已隐藏批保留原相对顺序，本次可见组按其实时顺序放在该批前方。从混合态直接「显示全部」时，新可见组保持原顺序、仍在恢复的旧图之前。本规格只保证贴图之间的顺序。
- **不抢焦点，可找回。** 批量恢复不得调用 `PinWindowController.show()`、`makeKeyAndOrderFront` 或主动激活应用；如用 `orderFrontRegardless()`，仍需按记录的顺序相对排列，不能靠该 API 自行记忆。保持当前前台应用的键盘焦点，不主动切 Space。屏幕布局没变时保留原位置；拔屏、换主屏等导致原位置不可用时，在显示前移到仍连接的屏幕的 `visibleFrame` 内。能完整放入就完整放入；原窗口比可用屏大时至少让用户能看见并找回窗口，不为此重建窗口或改变大小、缩放。

## 3. 快捷键、图标与菜单

### 全局快捷键

配置键 `togglePinsVisibility`，动作名 **隐藏/显示全部贴图** / **Hide / Show All Pins**。新装和旧版 `config.json` 缺字段时均为未绑定（`HotkeyBinding.unbound`，`isUnbound == true`），不尝试注册任何默认键，不改已有绑定或引入升级冲突。在「设置 → 快捷键」可录制自定义、清除和恢复默认（回到未绑定）；中英文设置搜索均可找到。用户绑定后的冲突提示沿用既有机制。

### 系统菜单栏图标：方案 3 · 叠放卡片取景框 + 数字

- **N = 0：** 保留 `AppMain.swift` 的原版 **18 pt 光学取景框模板图标**与原占位，不显示数字 0。
- **N ≥ 1：** 沿用原版造型。主取景框略向左下微偏，右上方探出一层圆角卡片边线，边线约 **42%–48% 透明度**（模板图 alpha 约 0.42–0.48，仅淡化叠层）；两层要一眼能分开，表达「后面收着一叠贴图」。图标右侧紧跟清晰、圆润的等宽数字 `N`（如 `1` / `8` / `18`）。整个组合仍是纯 macOS 模板图（`isTemplate = true`），由系统自动适配浅色和深色菜单栏；给数字留足宽度，1× 1080p 与 2× Retina 均可读。
- 隐藏张数变化时立即刷新图标和数字，不等用户点开菜单。只统计用户隐藏的存活贴图。

### 菜单文案

| 入口与位置 | 条件 | 中文 | English |
| --- | --- | --- | --- |
| 系统菜单栏，「贴图或恢复」正下方 | 有可见贴图 | 隐藏全部贴图 | Hide All Pins |
| 同上 | N > 0 | 显示全部贴图（N 张） | Show All Pins (N) |
| 系统菜单栏，既有关闭全部项 | N > 0 | 关闭全部贴图（含 N 张已隐藏） | Close All Pins (including N Hidden) |
| 贴图右键，「关闭全部」上方 | N > 0 | 显示全部贴图（恢复 N 张） | Show All Pins (N Hidden) |
| 同上 | 贴图右键菜单可打开时始终显示 | 隐藏全部贴图 | Hide All Pins |
| 贴图右键，既有关闭全部项 | N > 0 | 关闭全部（含 N 张已隐藏） | Close All (including N Hidden) |

`N = 0` 时，「关闭全部」两处均保留原名和原有显示规则。系统菜单栏只在与**当前 Toggle 方向一致**的条目上标快捷键提示（混合态标在「隐藏全部贴图」），未绑定不标；不能让同一个键指向两个菜单动作。

「**显示**已隐藏的贴图」找回尚未关闭的窗口；`F3`「**恢复**已关闭的历史贴图」读取历史，二者不互相替代。右键「显示全部贴图（恢复 N 张）」中的括号只说明本次显示的数量，不表示读取历史。

## 4. 工程护栏

| 边界 | 必须满足 |
| --- | --- |
| 空桌面仍达上限 | 普通数量上限与超大贴图限制都按原规则判断；若 `N > 0`，保留失败原因并提示「当前已有 X 张贴图（其中 N 张已隐藏）」，指明可从菜单栏显示后关闭部分贴图，也可走既有「关闭全部」。截图点「贴图」被拒时，**不结束会话、不丢选区和标注，仍可复制/保存**。菜单显隐在截图会话中受保护，需先结束该会话再使用，不强制弹回旧图。 |
| 标注、边框和穿透 | 用户隐藏态与标注临时让位分开；单张标注只从可见贴图开始。`finishAnnotation` 的保存、确认、取消等回显路径不能显示用户已隐藏或已关闭的图。`⌃F3` 切边框、取消贴图穿透仍更新适用贴图的属性，隐藏贴图不会因此出现；恢复显示后使用更新后的属性。 |
| 活跃会话 | 全局热键、状态栏和贴图右键共用同一执行保护。首屏抓取（遮罩尚未出现）、截图编辑及保存（遮罩暂时移出也算）、长截图进行中均不得切显隐；菜单显隐项不可执行，热键不改状态，也不排队延后执行。普通框选、选区 OCR 与长截图初始画面用已抓的首帧，切显隐不回写旧像素；抓新帧前已经隐藏的贴图不应入镜。长截图实时抓取期间不得因本功能弹回旧图。 |
| 单张关闭与关闭全部 | 关闭单张时移除其隐藏记录和顺序记录；关闭最后一张可见图而仍有隐藏图，转为全隐藏。关闭全部包含可见和隐藏窗口，清空隐藏状态，按既有规则写关闭历史；关闭不应被晚到的标注回调撤销。 |
| 正常退出与重启 | 隐藏但未关闭的图像仍视作未关闭贴图，正常退出走既有安全保存、历史上限及失败处理；取消或保存失败导致退出未完成时，不丢当前隐藏状态。重启后临时隐藏计数清零、原版图标恢复，不自动把整批贴回桌面；历史仍按原方式逐张恢复。 |

## 5. 源码定位（按符号）

| 接入点 | 文件与现有符号 |
| --- | --- |
| 热键配置、注册、设置 | [PaletteAndConfig.swift](../Sources/AirSnipCore/PaletteAndConfig.swift)：`HotkeyBinding.unbound`、`HotkeyConfig.init(from:)`、`AirSnipConfig.hotkeyConflicts`；[SystemServices.swift](../Sources/AirSnipApp/SystemServices.swift)：`GlobalHotkeyManager.Action`、`registerBindings`；[SettingsWindowView.swift](../Sources/AirSnipApp/SettingsWindowView.swift)：`HotkeysSettingsPane`、`HotkeyRow`、`ShortcutRecorder`、`SettingsSearchResultsPane`。 |
| 调度、状态栏图标和菜单 | [AppMain.swift](../Sources/AirSnipApp/AppMain.swift)：`AirSnipAppController` 的 `hotkeyManager.onTrigger`、`setupStatusBarItem`、`makeMenuBarTemplateIcon`、`menuNeedsUpdate`、`populateStatusMenu`、`applyMenuShortcut`；会话状态 `isCapturingSnapshots`、`activeCaptureSession`、`activeLongshotSession`。 |
| 窗口与右键、名额及属性 | [PinWindowController.swift](../Sources/AirSnipApp/PinWindowController.swift)：`PinManager.windows`、`canPreparePin`、`remove`、`windowIsClosing`、`closeAll`、`toggleAllBorders`、`restoreAllClickThrough`；`PinWindowController.hide` / `show`、`finishAnnotation`、`windowDidChangeScreen` / `refreshDisplayBounds`；`PinCanvasView.menu(for:)`。 |
| 新贴与异步接纳 | [AppMain.swift](../Sources/AirSnipApp/AppMain.swift)：`triggerPinOrRestore`、`pinFromClipboard`、`makeSessionCoordinator`；[PinWindowController.swift](../Sources/AirSnipApp/PinWindowController.swift)：`PinManager.createPin`、`reservePin`、`restoreLastClosedPin` / `restoreAfterSettings`；[ClosedPinHistory.swift](../Sources/AirSnipApp/ClosedPinHistory.swift)：`restoreLast` / `offer`（仅接纳后移除历史条目）。 |
| 截图和长截图 | [CaptureOverlayController.swift](../Sources/AirSnipApp/CaptureOverlayController.swift)：`CaptureSessionCoordinator.startWithSnapshots`、`startPinAnnotation`、`finishWithPin`、`finishWithSave`、`finishWithOCR`、`finishIntoLongshot`、`cancelSession`；[SystemServices.swift](../Sources/AirSnipApp/SystemServices.swift)：`ScreenCaptureService.displayReaders` / `queryOnScreenWindowsGlobalTopDown`；[LongshotCaptureSource.swift](../Sources/AirSnipApp/LongshotCaptureSource.swift)：`LongshotCaptureSource.capture`。 |
| 退出与历史保全 | [AppMain.swift](../Sources/AirSnipApp/AppMain.swift)：`AirSnipAppController.beginQuit`；[PinWindowController.swift](../Sources/AirSnipApp/PinWindowController.swift)：`PinManager.prepareQuit` / `finishQuit`；[ClosedPinHistory.swift](../Sources/AirSnipApp/ClosedPinHistory.swift)：`remember` / `prepareQuit`。 |

## 6. 实施验收

以下为实施会话的验收契约，不是实现或测试通过记录。Core/App 用例分别落在 `Tests/AirSnipCoreTests/`、`Tests/AirSnipAppTests/`，使用隔离的配置、剪贴板和历史目录，通过正常入口驱动；需控制异步时序时，在相应接纳边界挂起回包。

| 用例 | 自动化场景与通过条件 |
| --- | --- |
| C1 · 默认和升级（Core） | 新配置、旧配置缺字段均 `isUnbound`；旧用户自定义的全局键和编辑器内键不被新动作占用或改写。自定义与显式解绑可编码／解码往返，解绑不被补成默认键。 |
| A1 · 设置和注册 | 未绑定不注册；自定义键能触发正确动作，清除及恢复默认后不再注册。设置页和中英文搜索可找到同一动作，引用的是同一配置值。 |
| A2 · 四态 Toggle 和原窗口 | 覆盖 §1 四态及全隐后第二次按键恢复；从菜单可直接在混合态选清场或全显。比对窗口实例、位置、大小、缩放、透明度、边框、穿透、置顶属性，验证隐藏不改名额、不写历史。 |
| A3 · 三类新贴与慢历史 | 隐藏后用截图贴图、`F3` 贴剪贴板、`F3` 恢复历史分别只显新图。挂起清场前的历史读回包，在热键和菜单清场后放行，验证不入窗、不消耗历史；清场后再发的有效请求正常接纳。 |
| A4 · 叠放、焦点和换屏 | 先贴 A、再贴重叠的 B，再标注 A 使 A 盖住 B；恢复后 A 仍在 B 前，混合态新图留前，不走设 key／激活路径。模拟原屏消失时，恢复目标帧能在存活屏幕找回，保留原实例、大小和缩放。 |
| A5 · 图标与双语菜单 | `N = 0` 仍是原版 18 pt 模板图；`N = 1 / 8 / 18` 生成带相应数字的模板图，状态变化无需开菜单即可刷新，并能切回原图。比对 §3 两处菜单的条件、位置、双语、关闭计数和快捷键提示；混合态无重复提示。 |
| A6 · 名额与截图失败 | 覆盖普通上限（例如 20 张全部隐藏）及已有超大图被隐藏两种拒绝，校验提示含总数和隐藏数；通过 `F3` 和截图入口验证不误建图、不自动恢复旧图，截图保留可继续复制／保存的原选区与标注。 |
| A7 · 会话保护 | 分别挂起首帧、截图编辑／保存、长截图会话，尝试热键及两个菜单入口；无显隐副作用或延后重放。结束后新显隐请求可执行；普通截图／OCR／长截图收尾不把旧图显示出来。 |
| A8 · 属性、关闭与历史 | 验证标注结束与取消不显示已隐藏图，边框及穿透更新不弹图；关闭最后可见图转全隐藏。单张关闭清理对应记录；关闭全部含隐藏图并按旧上限写历史，图标和菜单回到无贴图。 |
| A9 · 退出与重启 | 混合态、全隐藏态正常退出均沿用历史上限（含 0）；保存失败导致取消退出时保留状态。用同一隔离配置重新启动，隐藏计数为 0、无批量自动铺图，允许按既有路径恢复已存历史。 |

**必要实机观测（不能用模拟代替）：**

- **焦点和叠放：** A/B 重叠且已因标注改变前后顺序，分别用热键和菜单隐藏／显示；对比隐藏前和恢复后的实际叠放顺序，并确认能在原前台应用继续输入。混合态从状态栏直接显示旧图，新图仍在前。隐藏期间拔掉副屏、换主屏、切 Space 或进入全屏后再显示，贴图可找回、不主动切换空间。
- **抓屏像素：** 用易辨认的贴图覆盖文字，清场后立即分别框选、截图 OCR、启动长截图。首帧及长截图实时帧均不带已隐藏贴图，尤其观察长截图整屏分支；会话中尝试显隐不会影响输出，完成后隐藏图仍在隐藏态。
- **图标和菜单：** 浅色／深色分别在 1× 1080p 和 2× Retina 的真实状态栏观察 0、1、8、18 张，在实尺寸下确认叠层清楚、数字不截断，0 张与原版一致；打开两处菜单确认「显示」和「关闭」不易误点、提示方向与实际按键动作一致。

**交接：** 在新的实施会话用 `$implement`；相关 Core/App 用例通过后，跑全量 `swift test`（0 失败）、`swift build -c release`（0 告警）和隔离 `CFFIXED_USER_HOME` 下的 `sh scripts/test-app-smoke.sh`（既有 7/7 通过）。双轴审查中，规格轴逐条对照本文及验收矩阵，标准轴对照仓库规范与既有调用约定；分别记录自动化和实机观测结果。
