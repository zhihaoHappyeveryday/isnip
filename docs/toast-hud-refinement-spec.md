# 提示 UI 优化规格

**设计已评审，待实现。** 以 v1.0.11（`b0b71e7`）为基线。本文演进并替代[浮动提示改造设计](toast-redesign.md)中的尺寸、材质、动效和取色反馈；屏幕选择、提示替换、贴图数量和业务出口等未变规则继续沿用。下文源码行号指向实现前的基线。

视觉基准为已通过评审的 `toast-before-after-cards.png` 和 `toast-in-desktop-context.png`（`/tmp/isnip-toast-ui-preview/`，@2x）。桌面是同锚点、同逻辑点尺寸的模拟；放大镜小图用于对照反馈位置和状态，不作为重做像素放大镜布局的依据。

## 范围与现状

- **桌面浮动提示**仍由 `ToastHUD` 承担。基线使用不透明暖白 `#FFFDFA` / 1 pt `#ECEFF3` 边框、或深蓝灰 `#222B37` / 1 pt `#465261` 边框。单行成功是 16 pt 半粗、47 pt 高、12 pt 圆角、26 pt 圆形图标；有指引时为 18 / 14 pt、参考 322 × 77 pt、15 pt 圆角和 38 pt 图标。[基线排版](../Sources/AirSnipApp/ToastHUD.swift#L140)
- **画布内反馈**仍由截图遮罩绘制。[取消确认横幅](../Sources/AirSnipApp/CaptureOverlayController.swift#L3034)、[选区尺寸胶囊](../Sources/AirSnipApp/CaptureOverlayController.swift#L1539)和[工具栏气泡](../Sources/AirSnipApp/CaptureOverlayController.swift#L2992)不并入 `ToastHUD`，维持原样。画布只新增像素放大镜 `[C]` 的成功态。系统权限弹窗、OCR / 翻译结果和其他按钮原位反馈不改。

## 桌面浮动提示

### 分层与排版

尺寸为逻辑 pt，以下给出评审图的实现目标。使用 macOS 系统字体（SF Pro / 中文 PingFang SC）和 SF Symbols，实测文案宽度，不按字符数估算。

| 层级 | 何时使用 | 尺寸与语义 | 默认停留 |
| --- | --- | --- | --- |
| **L1 · 高频轻确认** | 「已复制」「已保存」等复制或保存成功 | 37 pt 高（36–38 pt），两端全圆角 `height / 2`；14 pt semibold（13.5–14 pt）；21 pt 圆形语义底（20–22 pt）配绿勾。胶囊随内容收紧。 | **1.0 s**，由 1.5 s 收短 |
| **L2 · 状态切换** | 「贴图穿透已开启」「已重新抓屏」等单行状态 | 与 L1 同高、同圆角、同字号，以低饱和岩蓝区分；穿透、重抓分别用指针、刷新语义图标。 | **1.5 s**，短状态允许 1.0–1.5 s |
| **L3 · 阻塞指引** | 「贴图已达上限」等需要告诉用户下一步的警告 | 15 pt semibold 标题、12.5 pt 常规指引；短文 60 pt 高、14 pt 卡片圆角、32 pt 图标底（30–32 pt，9 pt 圆角）配琥珀色警告符号。卡片宽度随内容在 **260–380 pt** 内调整，右上角可显示数量徽章。 | **3.0 s** |

- **L1 / L2 光学留白。** 目标为左侧 9 pt、图标与文字间 7 pt、右侧 13 pt，以平衡左侧圆图标的重量。常用文案保持单行；屏幕确实容不下时才自然换行、增高，不截字或缩字号。保留既有调用方提供的自定义符号。
- **L3 测量顺序。** 目标为左侧 11 pt、图标与文字间 10 pt、右侧 12 pt、上下至少 9 pt；标题与指引间 3 pt。取「标题 + 徽章及间距」和「指引」的较宽者，加图标区与留白后收敛到 260–380 pt。目标屏不足时先遵守可用宽度（沿用两侧合计 48 pt 安全留白），下限也随之减小。先定宽，再分别换行并增高，不再写死 322 pt；「两行」是两个信息层级，不是行数上限。
- **数量徽章。** 与标题首行上沿对齐，右边留 12 pt；高度 18 pt、全圆角，最小宽 36 pt，左右各至少 6 pt，10.5 pt 半粗等宽数字。标题与徽章至少隔 8 pt，指引可使用徽章下方的完整文字列。新贴和恢复共用[贴图上限检查](../Sources/AirSnipApp/PinWindowController.swift#L217)，显示「贴图已达上限」/「关闭贴图，腾出位置后再试」及实际张数，例如 `4 / 4`；降限后有 7 张、上限 5，仍显示 `7 / 5`。保留现有中英本地化。
- **长短对照。** 评审图中「已复制」由约 115 × 47 pt 收到约 92 × 37 pt；短中文 L3 由 322 × 77 pt 收到 260 × 60 pt。英文长样例为标题 “Pinned image limit reached”、指引 “Close a pinned image to make room, then try pinning this image again.”；图中为 380 × 74 pt，正文完整换行。长样例用于验收排版，不替换现行英文产品文案。
- **既有非典型提示。** 无指引的警告仍用紧凑布局和琥珀色、默认 3 s；不补空行或丢弃调用方已有的数量。非状态切换但已有指引的信息（如[长图浏览提示](../Sources/AirSnipApp/PinWindowController.swift#L651)）共用自适应两层布局，仍为岩蓝信息。调用方显式传入的 `duration` 优先，保留 15 s 浏览提示及 [OCR 识别中的 `.infinity`](../Sources/AirSnipApp/OCRBubbleWindowController.swift#L216) 与[显式结束](../Sources/AirSnipApp/OCRBubbleWindowController.swift#L274)，不把它们压成 1.5 s。

### 微透抬升表面（Vibrant Elevated Surface）

从后到前为轻度 `NSVisualEffectView` 磨砂（取窗后背景）、高不透明语义着色层、描边及内容。**90–94% 指着色层的不透明度**，不是静止时把整张面板连字一起降透明；标题、正文、徽章和图标在停留时保持清晰。边缘连续圆角，磨砂与着色同轮廓裁切；不让系统阴影与自绘阴影叠成重边。

| 评审色值（sRGB） | 浅色 | 深色 |
| --- | --- | --- |
| 底材 | 暖白 `#FFFCF6` · 92% | 深石板灰蓝 `#1E2937` · 94% |
| 描边与阴影 | 0.5 pt 淡灰外框（`#515E6C` · 28%），柔和弥散投影 | 内圈 **1 设备像素** `rgba(255,255,255,0.12)` 高光，外圈 `rgba(0,0,0,0.40)` 细压边，带柔和暗影 |
| 标题 / 指引 | `#18242E` / `#273541` | `#F3F7FB` / `#E6EDF5` |
| 成功符号 / 图标底 | `#215B43` / `#E1F1E6` | `#A5E9C0` / `#284535` |
| 状态符号 / 图标底 | `#3B566D` / `#E7EEF4` | `#BED2E3` / `#2B4052` |
| 警告符号及徽章字 / 底 | `#4D2813` / `#F8EAD5` | `#FFE8D0` / `#412F25` |

深色内外线在 @2x 各占 1 像素（0.5 pt），按目标屏 backing scale 对齐，不把设备像素写成 1 pt。标题、指引、徽章文字与合成底色的对比度均须 **≥ 10:1**：评审色值按浅色覆黑、深色覆白保守估算，最低约 10.3:1 和 10.4:1；实现后仍需在密集亮色网页和深色代码上验证。系统减少透明度时，可用同主题不透明底材保可读性。外观仍按 iSnip 设置（浅色、深色或跟随系统），不可因面板不激活而错用材质。

### 动效与显示规则

1. **同一顶部锚点。** 沿用[屏幕和窗口层级选择](../Sources/AirSnipApp/ToastHUD.swift#L51)：有 `above` 用该窗口所在屏，否则主屏、首屏后备；居中，卡片完全展开时的顶边为 `visibleFrame.maxY - 22`（沿用点坐标取整）。保留[非激活面板](../Sources/AirSnipApp/ToastHUD.swift#L80)、鼠标穿透和原有 Space / 全屏行为。它显示在相关窗口（含截图遮罩）上方，不成为 key、不抢焦点。
2. **只透明度与中心微缩放。** 入场约 **0.14 s**，以卡片自身中心从 **0.97× 到 1.00×**，同时 `opacity 0 → 1`；退场约 **0.15 s**，只做 `opacity 1 → 0`。窗口位置和卡片中心不随动画移动，不做上下滑动、回弹或退场缩放。停留从触发到开始淡出计，不额外叠加入场时间。
3. **同时只显示一条。** 相同类型、标题、指引、数量，且主题和可用宽度仍可复用时，保留面板、从最后一次触发重算停留、不重放入场；如果已经在淡出，撤销旧淡出并恢复可见。不同内容立即接替；主题或宽度需要重排时沿用已有面板替换规则。新旧计时与动画各归自己的展示标识；旧 `dismiss`、淡出完成和迟到任务不得关掉或改暗新的提示。保留 `isShowing` 与当前 `Presentation` 的显式关闭语义。[复用与替换](../Sources/AirSnipApp/ToastHUD.swift#L64) · [退场](../Sources/AirSnipApp/ToastHUD.swift#L108)
4. **开关仍只管桌面完成提示。** 「[操作完成提示](../Sources/AirSnipApp/SettingsWindowView.swift#L520)」保留现有键、默认值、设置文案和各入口成功判定。普通截图、长截图、贴图复制图片 / 原文及保存、OCR 及条码原本会弹的成功 Toast，仍由原入口按设置决定；不上升成 `ToastHUD` 内的全局过滤。贴图上限、失败与权限通知、状态切换及显式进度不受这个开关影响。像素放大镜 `[C]` 不再走桌面成功 Toast，见下文。

## 像素放大镜：按 C 复制 HEX

### 基线路径与测试

- [`OverlayCanvasView.keyDown`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3821)先处理内联编辑与原有快捷键优先级；[取色分支](../Sources/AirSnipApp/CaptureOverlayController.swift#L3900)在无选区、有屏幕快照、无 Cmd / Ctrl 且为 `kVK_ANSI_C` 时执行。它把 `cursorPoint × backingScale` 四舍五入、限制到快照像素范围，再从 `rawBuffer` 读取中心像素；`C` 为大写 `#RRGGBB`，`Shift+C` 为 RGB 文本。[颜色格式](../Sources/AirSnipCore/ImageCodecs.swift#L76)
- 基线调用 [`OutputService.copyStringToClipboard`](../Sources/AirSnipApp/SystemServices.swift#L443)，同步清板一次、写 `.string` 一次；目前取色分支没有使用返回的写入结果。随后按[当前完成提示设置](../Sources/AirSnipApp/CaptureOverlayController.swift#L182)决定是否弹「已复制 …」，再立即调用 [`cancelSession()`](../Sources/AirSnipApp/CaptureOverlayController.swift#L544)。`cancelSession()` 通过 `closeAllWindows()` 移除所有遮罩、解绑画布、结束拖拽，完成原有退出回调。立即退出意味着旧版无法留在画布上显示绿勾。
- [`ClipboardActionTests` 的 Cmd+C](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L61)测的是已有选区的图片复制，不是裸 `C` 取色。`CaptureCursorTests` 覆盖[退场](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L625)和[迟到回调](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L674)；基线未找到直接验证裸 `C` 的 HEX 文本、`Shift+C` 的 RGB 文本或键帽确认的测试，本次实施须补足。

### 已确认时序：立即复制，闪勾后自动退出

1. **复制仍同步。** 保留取样、格式、快捷键优先级和输出服务；每次合资格的 `C` 按下只写一次，立即可粘贴，不等 0.5 s。只在写入成功且当前画布会绘制放大镜时进入确认态；写入失败不报成功、走原退场，不补写。基线[选窗状态不绘制放大镜](../Sources/AirSnipApp/CaptureOverlayController.swift#L1460)，该状态仍可按原分支复制，之后立即退场，不临时造一只放大镜，也不改成顶部 Toast。
2. **只改键帽本身。** 在[放大镜的 `capRect`](../Sources/AirSnipApp/CaptureOverlayController.swift#L1674)里绘制确认态：保留原 18 × 14 pt 位置与 3.5 pt 圆角，用居中的 SF Symbol `checkmark` 代替 `C`。绿勾 `#B4F8CB`、深绿底 `#244938`、绿细边 `#579875`。只标记画布重绘；像素网格、色块、HEX 文字、坐标和放大镜跟随逻辑不变。不生成窗口或新的命中区域。**无论「操作完成提示」开关开或关，成功时都闪勾，且从不弹「已复制 #HEX」。**
3. **续时与自动退出。** 在原遮罩留出 **0.5 s** 看绿勾。每次再按 `C` 重新取样并同步复制，撤销前次计时，从最后一次成功起再计 0.5 s；系统长按自动重复不视为另一次按下。以当前会话为范围，只保留一份待退场计时和对应画布；更新时清掉旧确认，不让旧计时抢先关窗。到点先清确认态、恢复 `[C]` 的绘制状态，再调用原 `cancelSession()` 一次。**不会为了看恢复后的键帽再留一帧或多等；下次进入遮罩显示默认 `[C]`。** 不改退出的焦点归还、回调顺序，也不在到点时再写剪贴板。
4. **其他输入与清理。** `Shift+C` 保留立即复制 RGB、按原设置显示桌面成功提示及立即退场，不闪 `[C]`；有选区时 Cmd / Ctrl+C 仍复制图片。等待期内鼠标移动不续时；用户若开始新框选或重抓，先清除旧取色确认和待退场计时，再执行原操作，不让旧计时中断新操作。Esc、完成、贴图、OCR、转入滚动长截图、外部取消或会话替换照原路径退出，不等计时。集中在[关闭遮罩](../Sources/AirSnipApp/CaptureOverlayController.swift#L556)前取消计时并清状态；[保存对话框临时隐藏](../Sources/AirSnipApp/CaptureOverlayController.swift#L491)时也清理，取消保存返回后不恢复旧绿勾。到期处理只作用于仍有效的同一个会话和最新一次确认。

## 下一阶段改动清单

- [ToastHUD.swift](../Sources/AirSnipApp/ToastHUD.swift#L39)：保留调用接口和窗口行为，替换排版、材质、默认时长与动效。标题、次行和数字分别测量；处理刷新与替换时，旧回调不能再改动新的呈现。
- [PinWindowController.swift：开启穿透](../Sources/AirSnipApp/PinWindowController.swift#L612)：旧版为「已开启穿透」加「可从菜单栏恢复贴图交互」两层；本次改为「贴图穿透已开启」的单行 L2，不再发次行。[菜单原有恢复入口](../Sources/AirSnipApp/AppMain.swift#L395)及穿透行为保持。上限判定不改；[重抓提示](../Sources/AirSnipApp/CaptureOverlayController.swift#L4331)沿用信息种类即可。
- [CaptureOverlayController.swift：取色](../Sources/AirSnipApp/CaptureOverlayController.swift#L3900)、[键帽绘制](../Sources/AirSnipApp/CaptureOverlayController.swift#L1674)和[退场](../Sources/AirSnipApp/CaptureOverlayController.swift#L544)：只对 HEX 分支替换成功反馈并延后该次自动退出。复用同步写入及其返回值，不改图片发布、RGB 格式、快捷键或设置实现。
- [ToastHUDTests.swift](../Tests/AirSnipAppTests/ToastHUDTests.swift)：保留续时、替换、窗口层级、主题和开关覆盖。将[长指引的旧 77 pt 高度断言](../Tests/AirSnipAppTests/ToastHUDTests.swift#L55)改为相对短款的扩展和文字不越界；[主题测试](../Tests/AirSnipAppTests/ToastHUDTests.swift#L141)验证新表面，不要求根层是旧实色。[长图浏览提示测试](../Tests/AirSnipAppTests/PinDisplayTests.swift#L124)同样适配子视图层级，保留互斥、锚点和关闭断言。复用 [`startWithSnapshots`](../Sources/AirSnipApp/CaptureOverlayController.swift#L315) 与原键盘夹具补取色覆盖。

## 回归验收矩阵

自动化用带已知像素的屏幕快照夹具、独立命名剪贴板或局部写入注入，不写用户的系统剪贴板或配置。计时用可控时间或有余量的时序断言，不靠刚好卡在 0.5 s 的真实睡眠。材质、遮挡、Retina 描边和真实双屏另做实机对照。

| 场景 | 通过条件 |
| --- | --- |
| **自动 + 视觉：L1 / L2** | 复制、保存和穿透、重抓在中英文代表文案中保持单行、约 37 pt 高、两端全圆角；岩蓝和绿勾区分清楚。穿透开启无旧次行，仍可由菜单复原。L1 到最后一次触发后约 1.0 s 开始淡出，L2 目标约 1.5 s。 |
| **自动 + 视觉：L3 自适应** | 用 `4 / 4`、降限后的 `7 / 5`、短中文、长英文和窄屏测试。短款约 260 × 60 pt，长款按文案增长至上限并换行增高；徽章不压标题，字号不缩水、无截断。新贴和恢复到上限时文案与计数一致，约 3.0 s 开始淡出。 |
| **人工：明暗材质与遮挡** | 在菜单栏下的亮色浏览器标签/地址栏、深色 IDE 顶部同点尺寸对照。两主题文字和徽章与其实际背景均 ≥ 10:1，磨砂不透出可辨的杂乱文字；浅色细外框、深色内外两道像素边及柔和投影可见。与评审图相比不扩大遮挡。 |
| **自动 + 视觉：动效与替换** | 固定窗口坐标和中心，进场 0.97× → 1.00× 同时淡入约 0.14 s，退场约 0.15 s 只有淡出。重复 F3 上限提示重用面板、续时、不重放入场，已在淡出则恢复可见；改变数量或换其他提示时只显示新卡片，旧退场任务及旧 `dismiss` 不影响它。 |
| **自动 + 人工：窗口与设置** | 上下层窗口、多屏 `above` / 默认屏路径与顶部 22 pt 锚点保持；遮罩上可见，不抢下层鼠标、键盘焦点。切换「操作完成提示」只影响原桌面成功入口；上限、失败、状态和 OCR 显式进度不受影响。`.infinity` 仍由所属流程关闭，15 s 浏览指引保持原行为。 |
| **自动 + 视觉：C 取色** | 对已知 `#3A7BFF`，开关开、关各一次：按键返回即可读到完整 HEX，仅一次写入；只有放大镜键帽绘制绿勾，矩形不变，无顶部 Toast。保持遮罩至 0.5 s 到点后原路径退场一次；重新打开是默认 `[C]`。写入失败不闪勾、不重试。 |
| **自动：续时与遮罩清理** | 在前一次期限前第二次按 `C`，读到新采样色，原期限不退场、新期限只退场一次；自动重复不产生额外写入。覆盖手动退出、重抓 / 新框选、取消保存返回、会话替换；旧状态或任务不接触新画布，也不重复发退出回调。 |
| **自动：邻近快捷键与复制回归** | `Shift+C` 仍写 RGB、立即退场并按设置显示原成功反馈；不显示放大镜的选窗模式复制 HEX 后立即退场，不新增反馈表面。已有选区的 Cmd / Ctrl+C 等图片复制维持先退场、再单次发布；保存、贴图、OCR 的输出和原位反馈不变。 |

实施阶段先跑相关 `AirSnipAppTests`（Toast、取色、剪贴板入口、光标退场、OCR 和贴图浏览），再跑全量 `swift test`；记录实机项和未覆盖项。本文仅定规格，不代表实现、测试或实机验收已完成。
