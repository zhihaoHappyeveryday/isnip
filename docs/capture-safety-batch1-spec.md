# 截图安全 Batch 1：正确性与隐私止血规格

**状态：已按独立红队评审修订，Batch 1 已实施；真实窗口烟测须在已获录屏权限的环境验收。** 源码及测试锚点以当前 HEAD `15f9c64` 为准，含裸 `C` 的 0.5 s 原位反馈；实施后优先按符号名定位，不依赖行号固定。**硬前置顺序：Batch 1 → [Batch 2](resource-budget-batch2-spec.md) → [Batch 3](capture-smoothness-batch3-spec.md)。** 本批先合入并通过回归；不依赖后两批或并行的提示 UI 规格。

## 问题与目标

| 问题 | 基线证据 | 本批目标 |
| --- | --- | --- |
| 带标注的输出可能交付原图或漏掉单个模糊 | [合成原图回退](../Sources/AirSnipApp/CaptureOverlayController.swift#L4528)；[模糊失败可直接跳过](../Sources/AirSnipCore/AnnotationRenderer.swift#L250)；[绘制后仍可返回整图](../Sources/AirSnipCore/AnnotationRenderer.swift#L95) | 本应绘制的标注只要有可检测的失败，就不交付任何图像；保留编辑并提示。 |
| 异步窗口截图能覆盖同一遮罩的较新操作 | [异步返回及忙标记](../Sources/AirSnipApp/CaptureOverlayController.swift#L4416)；[替换底图及清标注](../Sources/AirSnipApp/CaptureOverlayController.swift#L4462) | 只接收仍属于当前会话、目标画布、选区版本和请求的结果。 |
| 隐藏保存中的遮罩被当成过期；快速保存失败也先退场 | [快速保存与另存为](../Sources/AirSnipApp/CaptureOverlayController.swift#L512)；[快速保存失败可转另存为](../Sources/AirSnipApp/SystemServices.swift#L734)；[用可见性清会话](../Sources/AirSnipApp/AppMain.swift#L551)；[结束回调无条件清引用](../Sources/AirSnipApp/AppMain.swift#L743) | 同一保存尝试成功才终止；取消或失败回到同一编辑会话；旧回调不得影响新会话。 |
| 长截图失权会丢成果；导出失败可交付首屏；撤销可被在途帧补回 | [取帧前失权取消](../Sources/AirSnipApp/LongshotOverlayController.swift#L516)、[取帧异常后失权取消](../Sources/AirSnipApp/LongshotOverlayController.swift#L556)；[导出回退](../Sources/AirSnipApp/LongshotOverlayController.swift#L1055)、[先释放再成图](../Sources/AirSnipApp/LongshotOverlayController.swift#L1096)；[撤销](../Sources/AirSnipApp/LongshotOverlayController.swift#L1038) | 失权时保住确认画布；导出失败不退场、不降级交付；显式撤销废弃待确认滚动步。 |
| 普通抓屏错误也进入录屏权限重置指引 | [截图权限与取帧错误分支](../Sources/AirSnipApp/AppMain.swift#L581)；[权限引导忽略错误参数](../Sources/AirSnipApp/SystemServices.swift#L65) | 权限不可用才进入权限引导；已授权的失败只报取帧故障。 |

### 术语与共同不变量

- **截图遮罩会话**：一份 `CaptureSessionCoordinator` 及其各屏画布，包含普通选区、直接选窗和长截图框选、OCR 框选、贴图标注、长图成图后的独立标注。**页面长截图会话**是框选之后独立的 `LongshotSessionController`，不复用前者的保存状态。
- **退场**指不可逆地结束会话、解除画布所属关系并交付结束回调。`orderOut` 只是暂时隐藏；不可据此推断会话结束。终止必须幂等，且每次输出最多交付一次。`@MainActor` 上先登记状态，再做可能重入的面板或回调操作，不持有跨模态循环的锁。
- **确认实帧**是当前长截图画布已通过现有尺寸、目标及取帧检查并接纳的真实画面。截图遮罩传入的 `initialFallbackCrop` 只是占位输入，不是确认实帧；哪怕拼接段数为零，一张已接纳的实帧也算成果。重建采集源或等待替换帧不撤销已有成果。
- **迟到结果不是新失败。** 检查会话身份、操作资格和代号在先；被作废的成功、空帧、错误和清理都不得产生面板、提示、像素写入或新任务。`Task.cancel()` 只是尽力取消，不作为正确性的唯一条件。
- 不改变 [同步单次剪贴板发布规格](clipboard-image-publication-spec.md#问题与发布约定)：成图成功时，有遮罩的复制仍先退场，再同步发布；返回后没有压缩任务回写剪贴板。合成失败不进入发布模块。本文不改变剪贴板写入本身失败时的现有行为。

## 1. 带标注图像必须完整合成后才能输出

### 1.1 共用输出闸口

应用于截图画布的完成（含贴图应用修改）、复制、普通保存、另存为和贴图。工具栏、画布快捷键、Return/小键盘 Enter 与双击空白选区等同类入口均经过同一闸口；见 [按键入口](../Sources/AirSnipApp/CaptureOverlayController.swift#L3983) 与 [成图后调用动作的入口](../Sources/AirSnipApp/CaptureOverlayController.swift#L4552)。

1. 按已有规则提交内联文字和序号，再从当前底图、选区、标注及坐标映射合成。是否零标注以**提交之后**的文档为准。纯 OCR（包括截图识字/翻译）和从选区转入长截图仍有意使用原始像素，分别见 [OCR](../Sources/AirSnipApp/CaptureOverlayController.swift#L4572)、[长截图交接](../Sources/AirSnipApp/CaptureOverlayController.swift#L4594)；它们不享有这条打码输出承诺，不在本批改成读取标注图。
2. 零标注保留原图直出和普通贴图独立裁片路径。有标注必须经过合成并取得成功结果；**任何失败都不得以未标注底图顶替**。无选区等无输出资格的操作仍按既有方式处理，不报成标注合成故障。
3. 以**最终成图**及既有图形规则判定是否应画；窗口化贴图不能用当前可见窗口代替原图范围。模糊先按既有最小尺寸规则过滤，再用与实际取样一致的坐标映射，把模糊框换算成源图物理像素半开区间，与 `(0..<outW, 0..<outH)` 相交。有非空交集就必须画；不要用 `outW / pixelsPerPoint.width` 等反算出的逻辑边界判定，以免贴边时的 1 ULP 误差将合法模糊误判为合成失败。仅有意不产生像素的对象（如空文本、未达尺寸的模糊、完全在成图外的效果）才是成功的无绘制项；不可用「分配/裁剪返回 `nil`」倒推无绘制。光效等影响整幅图的标注按整体效果判断。
4. 对应绘制的模糊，如果所需原像素不可读、有效区域裁剪失败或模糊位图无法创建，严格输出渲染须将失败传播给整图。其他应绘制对象的可检测错误、输出上下文或整图创建失败同样中止。预览保持现有交互；不能把预览用的静默跳过作为输出成功。该契约不承诺能从系统终止进程或不可恢复的分配陷阱中恢复。
5. 窗口阴影独立于标注。仅在标注已完整合成后，可以因阴影生成失败而用**已合成图**交付；零标注时也可使用正常无阴影图。不得用阴影分支绕过合成失败。

### 1.2 出错后的屏幕和草稿

- 合成失败发生在打开保存面板、暂时隐藏遮罩或退场之前。保持同一遮罩、同一底图、选区、已提交的标注、选中项及撤销/重做栈。既有的正常提交可按现有规则增添一个可撤销编辑、清除相应重做分支；**失败本身不清栈、不回滚已提交文字、不再制造一条撤销记录**。下一次操作可继续编辑、撤销或重试。
- 原生编辑控件可能在点击工具栏时已提交（[mouseDown](../Sources/AirSnipApp/CaptureOverlayController.swift#L3344)），输出入口也有[提交逻辑](../Sources/AirSnipApp/CaptureOverlayController.swift#L4314)。保障的是按现有规则完成提交的内容与文档历史；**不复原已结束的输入法标记串、候选窗、原生插入光标或选词状态**，也不改写编辑器正在处理的按键规则。
- 每次有效失败提示一次警告，说明「标注未完整生成，未输出，可重试」，沿用现有非模态警告方式；不受「操作完成提示」开关影响。不打开另存为，不置换原贴图，不调用发布/保存/新建贴图或结束回调，不发成功提示。

## 2. 窗口截图请求按会话和选区版本接纳

- `CaptureSessionCoordinator` 管理当前交互画布、选区版本和至多一个**有效**的孤立窗口请求。每次请求记录会话身份、画布身份、选区版本与不复用的请求代号；相同窗口或相同矩形也不能重用代号。请求开始和作废均在主线程。
- 下列操作在**开始或提交改变时**作废旧请求，递增版本并立即撤掉该请求的忙状态；不等系统取帧返回。可以尝试取消原任务。同一会话随后可发起新请求，即使原系统调用仍挂起。

| 触发 | 明确的作废时机 |
| --- | --- |
| 开始新一轮框选或选窗；移动、缩放、清除或重置选区；重新抓取遮罩自身 | 新框选从按下起就作废，不等拖出阈值或松手；键盘调整、取消原选窗、`resetSelectionState` 和自截图都纳入。实际切换选窗模式或 Tab 深度也作废上一请求，不改既有候选解析规则。 |
| 切屏 | 交互移到另一屏的遮罩（在另一画布开始按键/鼠标操作，含跨屏裸 `C`，或另一画布实际聚焦成为交互目标）时，先作废旧屏请求并清旧绿勾，再执行新屏动作。仅划过屏幕边界、更新悬停或重绘不算切屏；仍属于起拖画布的跨屏拖拽不转移交互目标。 |
| 开始标注或内联编辑、更新标注文档 | 选择标注工具、开始文字或序号编辑、绘制/移动/缩放对象、实际撤销或重做等都在改变草稿前作废，不要求已经新增对象。 |
| 接受输出、开始保存或终止 | 进入保存状态时作废；取消保存后显示原编辑，不复活旧请求。完成、取消、转 OCR/长截图、随贴图关闭而退场，以及拾色分支的 `Shift+C`、选窗态 `C`、写板失败均作废。同屏成功裸 `C` 是下述例外。 |

- 成功、空结果、错误及检查权限前，先在主线程核对：会话未退出且处于编辑态、画布仍属于本会话且是请求目标、版本一致、请求代号仍占有效槽位。只有通过者可清其他选区、更新底图和文档、刷新光标、提示或因失权结束当前遮罩。应用有效结果作为一次同步提交；不能在提交中途等待，或让本次更新误作废自己的接纳。
- 忙状态由当前有效请求拥有：[`captureAndPresentIsolatedWindow` 原无条件 `defer`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4418) 必须变为身份匹配才释放；A 失效后，A 的 `defer` 不得清 B 或重新开放 B 的重复结果。有效请求若权限已不可用，沿用选窗遮罩退出而不再弹系统授权的行为；仍授权而取帧为空/失败，或 `PixelBufferRGBA(cgImage:)` 转换失败，清绿勾、保留遮罩并按同一路径提示一次「窗口捕获失败」，不回退到屏幕裁片。作废请求不清绿勾、不提示、不取消会话。

### 2.1 裸 C 闪绿勾不是退场

- 保留 [`keyDown` 的拾色分支](../Sources/AirSnipApp/CaptureOverlayController.swift#L3964) 和 [`confirmColorCopy(on:)`](../Sources/AirSnipApp/CaptureOverlayController.swift#L325) 的行为：未选区、非选窗态的裸 `C` 成功同步写 HEX，只在当前放大镜原键帽闪绿勾 0.5 s，不发「已复制」Toast，不受完成提示设置影响。再按一次重新取色、写板和计时；移动鼠标或自动连发（含连发期间改变 Shift）不重写、不续期。保留 [`testBareCImmediatelyCopiesHEXAndKeepsOnlyTheMagnifierFeedback`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L580) 的原位像素、板版本和假时钟断言。
- **同屏裸 `C` 不增加选区版本，也不作废在途选窗。** 计时结束前，有效结果仍可提交：选窗成功在安装选区时清掉 `colorCopyConfirmation`；同屏在途选窗失败（「窗口捕获失败」警告）也先清绿勾及计时器，让用户能继续编辑或重试。旧屏或已作废的结果不能借机清当前画布的绿勾。实际跨屏按裸 `C` 先按上表切屏作废旧请求。拾色分支的 `Shift+C`（成功写 RGB 后按原设置提示）、选窗态 `C`（成功写 HEX 不闪勾、不发成功 Toast）及尝试写板失败（无成功提示、不重试）均立即终止并作废请求，不等待绿勾计时。
- 开始新框选、提交新选区、切换交互画布/选窗模式、自截图、进入保存、显式取消或其他退场均调用 `clearColorCopyConfirmation()`，同时清状态与计时器。定时器回调先核对会话和确认代号、画布仍归当前会话且是当前交互目标、会话显式处于 `.editing`，才清绿勾并终止一次；`panel.isVisible` 可另作显示条件，不能替代状态检查。已清除、已替换或进入保存的回调即便晚到也不关画布、不清较新的绿勾。

## 3. 普通截图与标注保存：成功才销毁

### 3.1 会话状态和入口

| 状态 | 可见性与允许的行为 |
| --- | --- |
| 准备/抓屏中 | App 侧的抓屏尝试从发起起有身份，直到成功装入新会话或失败；异步返回只有仍拥有启动资格才可装入遮罩。其他标注入口不在等待期间创建竞争的遮罩。 |
| 编辑中 | 沿用已有交互、重新聚焦以及菜单切换行为。`hasVisibleWindows` 可供界面和测试查询，但不用于判定旧会话应被销毁。 |
| 保存中 | 同一会话仍占用当前编辑位置，带唯一保存尝试代号。可以隐藏面板；不允许重聚焦隐藏面板、不启动另一次输出、不接纳窗口截图结果。重复保存、全局抓屏热键及状态栏菜单、F3、贴图标注入口都不能替换它或排队补执行。已排队的 F3 在真正接受剪贴板或历史贴图时也核对；若因保存中拒绝，不消耗历史记录或复制身份，原完成回调仍需结束。 |
| 已终止 | 终止一次。只有当前拥有该身份的会话才能清 App 侧的引用。被替换或已显式关闭者的回调不显示面板、不应用标注、不发提示、不清新会话。 |

旧会话替换时先明确终止旧会话，不能依赖窗口碰巧不可见。`isCapturingSnapshots` 对权限引导期间的抗重入仍保留：只由拥有它的启动尝试释放，维持引导返回后再由主队列释放的顺序。除共享抓屏入口已有守卫外，`AppMain.swift` 的 `triggerPinOrRestore`（含延迟接纳）、`startPinAnnotation`、`startStandaloneAnnotateSession`、`triggerSelectionTranslation` 均补 `!isCapturingSnapshots`，在读取/创建竞争会话或进入提示前拒绝。测试中直接以成图调用保存且没有面板的既有内部用法可继续覆盖写盘；不得因此放宽已登记的生产会话的身份校验。

**F3 要守两次。** [`ClosedPinHistory.askMain`](../Sources/AirSnipApp/ClosedPinHistory.swift#L319) 经 `onMain` 投递于 `.common`（含 `.modalPanel`），选择位置或保存失败提示期间也会执行。把检查当前 App/会话资格的 `canAcceptRestore()` 放在 [`restoreLast(if:accept:completion:)` 的两个闭包](../Sources/AirSnipApp/PinWindowController.swift#L169)最顶部（解开弱引用后），在 `if:` 中先于 `handleClipboard()`，在 `accept:` 中先于 `guard let snapshot`。保存中/抓屏中等不合资格直接返回 `false`：`snapshot == nil` 不得绕过检查并被当作同意删不可读条目。被这次守卫拒绝的恢复不消耗记录或复制身份、不发不可读警告，仍完成原请求的 completion。

### 3.2 一条保存路径，两种打开方式，三种结果

1. 成图成功才登记保存尝试，按第 2 节作废待取帧；快速保存和另存为共用准备步骤，包括先调用 `clearColorCopyConfirmation()`。结束拖拽、清 Space 按住状态，记录本来可见的面板，并用可逆的 `orderOut` 隐藏后再保存。保留控制器、画布和文档，**不能**先调用不可逆的 `closeAllWindows()`，也不能因移除它而漏清快速保存的绿勾。
2. 快速保存按既有目录、格式和偏好尝试写出，失败可进入**同一次**保存尝试的另存为。回调保留 `forceDialog || config.askBeforeSave` 的语义：显式另存为或「保存前询问」均向 `onSaveImage` 传 `true`，直接选位置。内部区分 `saved`（实际写入成功）、`cancelled`（未选位置或取消）、`failed`（最终写入失败）；默认路径写入失败若还可回退，不算最终失败。保留既有格式兼容、独立文件压缩和保存偏好合并行为。
3. 保存面板及失败提示可能运行嵌套事件循环。**继续写盘之前**（尤其选位置返回后）及**返回处理结果之前**均校验会话与尝试身份和未终止状态；显式关闭（如原本就会结束贴图编辑的「关闭所有贴图」）立即终止并作废。失效尝试若尚未写盘，不再写文件；若文件已写成，不回滚文件、不触发额外偏好更新或界面成功反馈。保存接口不能只在最外层返回后检查，否则嵌套期间已失效的选择仍可能落盘。
4. **成功且仍有效：** 仅在会话与尝试身份的第二次检查通过后，才占住终止状态、应用贴图标注、合并这次保存返回的偏好变更并按设置提示「已保存」。`AppMain.saveImage` 不得在校验之前自行更新偏好或发 Toast；底层先返回结果和变更内容。同一尝试只退场并通知一次。**取消或失败且仍有效：** 回到同一编辑会话，恢复原先可见面板和当前目标的光标资格，不恢复绿勾或已结束的拖拽，保留提交后的草稿与历史；取消无成功提示或错误弹窗，最终写入失败只显示一次保存失败提示。二者都不写入保存偏好、不应用替换贴图、不调用结束回调。普通保存不增加任何剪贴板发布。
5. **页面长截图保存不占这个编辑状态。** [`makeLongshotSession`](../Sources/AirSnipApp/AppMain.swift#L779) 的完成（复制、保存、标注、OCR）、取消及速度回调在清引用或做任何副作用前核验 `activeLongshotSession === ls`，不得让旧会话回调清掉后来者。有效成图先按第 4 节结束会话，App 端接纳保存回调后解除所属引用，再同步发布剪贴板一次，再保存或选择位置。保存此时是独立操作，不以旧长截图会话仍存活为条件。取消不撤销复制、不弹「已复制」或「已保存」；成功只按设置提示「已保存」。这不意味着长截图**成图失败**也可以退场。

## 4. 页面长截图：失权、成图失败和撤销

### 4.1 失权时保留确认画布

- 使用录屏权限预检作为依据。开始/重启取帧时检查；在 `captureLiveFrame` 和 `startSessionLoop` 对有效空帧/不可用/异常的分类中，先校验任务资格，再查权限，**之后**才走 `targetChanged` 或一般错误分支。未取消且仍授权时不把这些错误报成失权。对过期或已取消的结果不查权限、不分类。不添加空闲轮询，不要求在没有取帧尝试或用户动作时主动发现录屏失权。
- 将 `hasLiveFrame` 的两种职责拆开：`hasConfirmedFrame` 在首张实帧接纳时从 `false` 变为 `true`，此后到退场不重置；`needsSourceRebuild` 单独记录是否要重建采集源。获辅助功能授权后重建只改源状态；等待新源/替换帧不清 `hasConfirmedFrame`，不改已有确认画布。新帧按已有资格及重连/位置规则接纳，才可更新成果。首帧等候、失权及导出测的是确认实帧，不是源是否重建完。
- **没有确认实帧**而发现失权：取消退出，不交付遮罩占位图。**至少一张确认实帧**：保留确认画布、预览及面板，进入「仅可操作现有成果」状态。这不是结束，也不是普通暂停。通过 `ToastHUD.show(..., kind: .warning, above: controlWindow)` 提示「录屏权限不可用，仍可保存或复制已确认结果」；`statusHint` 仅用短状态词（如「仅可导出」）。导出失败也按此方式放长文案。不要让 [544/584 pt 控制栏](../Sources/AirSnipApp/LongshotOverlayController.swift#L354) 的 [`.fixedSize(horizontal: true)` 状态](../Sources/AirSnipApp/LongshotOverlayController.swift#L1307) 把「保存/取消」挤出；中英文都给状态文案让位/截断，确保右侧按钮可见可用。
- 进入失权态即取消并作废当前取帧任务、清 `pendingScroll`、手动滚动期限和 `needsAccessibilityAuth`。禁用续截（含 Space），「授权」按钮随标记清除而隐藏，授权入口本身也拒绝调用（包括已排队动作）。拒绝新取帧、首帧重试、补抓/补尾、回退重截、程序滚轮及 AX 自动恢复；[全局滚轮监听](../Sources/AirSnipApp/LongshotOverlayController.swift#L477) 也不能重新启动。即便权限后来恢复，仍须另开会话才能取帧。可复制、保存、用确认画面进入标注或 OCR、对画布做本地撤销，或取消。
- 仍授权的取帧错误继续用既有长截图错误提示和暂停行为；不清已经确认的画布。不改长截图的拼接、匹配、限高或页面位置恢复算法。

### 4.2 导出失败保留重试机会

1. 接受保存、复制、标注或 OCR 时，先独占一次成图尝试，作废在途取帧；已有确认实帧时只从当前确认内容成图。不等未确认的滚动步，不补抓最后一帧；准备结果期间拒绝重复输出。
2. `hasConfirmedFrame == true` 时，`exportBuffer()` 或 `makeCGImage()` 失败都不得调用 `initialFallbackCrop` 交付替代图，`needsSourceRebuild` 不得挡住导出。[原首帧门槛 `finalizeSession`](../Sources/AirSnipApp/LongshotOverlayController.swift#L1062)保留：有运行中的边框面板、选区有已知目标且尚无确认实帧时，提前请求输出只提示等候；未启动的直接输出入口或无已知目标的运行会话可以沿用既有初始裁片。占位许可不扩展到失权或已有确认结果的会话。
3. **准备失败：** 用 `ToastHUD.show(..., kind: .warning, above: controlWindow)` 提示「长截图导出失败，结果已保留，可重试」，`statusHint` 仅用短状态（如「可重试」，失权仍为「仅可导出」）。不关闭面板、不清画布、预览或输出回调，不发取消/复制/保存等回调。回到可重试的暂停态（失权仍仅操作现有成果；尚未启动的可用原入口重试）。清本次成图占用，失败前排队的帧或滚轮事件不能重新启动循环。
4. **准备成功：** 先注销本会话监听和临时热键、关闭并解除面板内容，再进入终止态，最后只交付一次回调（含保存的同步复制）。本批调整的是「准备结果在不可逆退场之前」；保持[原收尾规则](longshot-lifecycle-hardening-spec.md#2-会话生命周期与退场顺序)中不等系统取消、先退场后回调、禁止终止重入等约定。显式取消或直接清理仍立即终止，分别保留原来的通知规则，不尝试导出。

### 4.3 暂停与显式撤销不是同一个动作

- 自动滚动发出一步并等待确认时，Space 暂停只阻止下一次滚动；已经发出的 `pendingScroll` 允许继续确认一次。未执行撤销又立即继续时，不重复发布同一滚轮步；保留已有暂停/继续规则。
- **显式撤销发现有待确认步时**：立即作废代号并取消其任务，清 `pendingScroll`，先封住成功/错误回调，再撤销最多一段已确认内容。即使没有已确认段可撤，仍应作废正在等确认的第一步。没有待确认步且没有可撤销内容时不改变画布。任何迟到帧都不能补回撤销的行、刷新已保存缩略图或清掉新任务句柄。
- 控制栏与快捷键执行同一撤销动作；在允许撤销的会话状态内，按钮以 `canUndo || pendingScroll != nil` 为可用条件。待确认步出现或清除时即刷新可用性，即使 `canUndo`（已有可撤段）没变化。
- 已发出的滚轮事件不能撤回，外部页面位置可能已前进。因撤销作废在途步后停在当前成果，等待明确的继续操作，继续的第一步走现有位置核实/重连规则；核实成功之前不发新滚轮、不接未经核实的帧，失败则保留结果和提示。没有在途步的普通手动撤销，不增加后台暂停或权限策略。

## 5. 录屏权限提示：仅在确实不可用时出现

- 普通抓屏及共用该入口的直接选窗、长截图框选、截图识字/翻译：在 [`captureAllDisplays`](../Sources/AirSnipApp/SystemServices.swift#L180) 前预检。`startScreenCaptureOverlay` 返回空快照不能静默结束：与抛错共用失败分支，仅当前启动尝试可复检权限并给出相应错误。预检或复检为不可用才进入[已有录屏权限引导](../Sources/AirSnipApp/SystemServices.swift#L65)；每个尝试至多一次。维持引导的防重及现有显式重置/重启流程，不因普通取帧错误追加系统授权请求。
- 预检通过且取帧抛错、无可用快照而复检仍授权时，返回普通取帧失败（例如「无法获取屏幕画面，请重试」），不给重置权限指引，不调用重置、重启或 `CGRequestScreenCaptureAccess`。取消或过期的启动尝试静默退出。孤立窗口和页面长截图分别遵守第 2、4 节，不二次进入应用级权限弹窗。
- 这里的分类以实际权限预检为依据，不用本地化错误字符串猜测权限；不改变辅助功能权限流程。
- `CaptureOverlayController.swift` 的生产入口所需 `PixelBufferRGBA` 创建、转换或必需裁片失败不能静默返回：有效选窗按第 2 节报错；自截图及进入长截图裁片失败保留原画布并提示；贴图/独立图编辑打开失败提示并结束未装入的尝试，保住原贴图/图像，不使用屏幕拟合图顶替独立原图。

## 后续批次的接口与边界

- **Batch 2 必须在本批合入并验收后实施。** 局部解码、分块渲染/长图存储、异步所有权、历史背压和文件压缩须复用本批的失败与会话守卫；阶段性重构不得重新以可见性代替状态。[现有贴图退场](../Sources/AirSnipApp/CaptureOverlayController.swift#L542) 不是接纳保证，本批只封住**合成失败**的贴图交付；Batch 2 增加「先查接纳再退场」，不扩充截图编辑状态。移除 `rawBuffer` 后的局部取色失败由 Batch 2 区分于本批的写板失败。
- **Batch 3 必须在前两批合入并验收后实施。** PNG 复用接 Batch 2 的文件提交接口；候选共享与实际指针路由接本批的画布归属/切屏、请求代号及 `colorCopyConfirmation`，不把普通跨屏悬停算作切屏。不改 ADR 0004 的同步单发、格式和 DPI 语义；本批不改压缩参数。
- 不重做工具栏、光标优先级或提示外观；长截图控制栏仅给必要按钮留出空间，复用已有 Toast 报失败和失权。不改历史或用户配置格式，不调整版本或发布计划，不补传发布附件。本批按以下回归独立验收，不等其他提示 UI 改动。

## 源码改动清单

下列是实施落点，不要求新增公开接口或严格照抄状态/结果命名；状态转移和结果由上文约束。

| 基线落点 | 实施内容 |
| --- | --- |
| [AnnotationRenderer.swift：`bakeOutput`](../Sources/AirSnipCore/AnnotationRenderer.swift#L55)、[绘制顺序](../Sources/AirSnipCore/AnnotationRenderer.swift#L169)、[模糊分支](../Sources/AirSnipCore/AnnotationRenderer.swift#L250) | 输出渲染能区分已有意不绘制和失败，传播模糊等绘制错误；共享几何规则，不把容错预览当成输出成功。 |
| [CaptureOverlayController.swift：`bakeCurrentSelectionOutput`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4513)、[`finishWithSave`](../Sources/AirSnipApp/CaptureOverlayController.swift#L512)、[`closeAllWindows`](../Sources/AirSnipApp/CaptureOverlayController.swift#L587) | 删除带标注失败的原图回退；成图后才执行动作；普通保存采用可恢复的状态和尝试守卫、幂等终止。 |
| [CaptureOverlayController.swift：`refocus`](../Sources/AirSnipApp/CaptureOverlayController.swift#L247)、[`confirmColorCopy` / `clearColorCopyConfirmation`](../Sources/AirSnipApp/CaptureOverlayController.swift#L325)、[`resetSelectionState`](../Sources/AirSnipApp/CaptureOverlayController.swift#L972)、[`keyDown`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3883)、[`selectTool`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4057)、[`beginInlineTextEdit`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4252)、[`captureAndPresentIsolatedWindow`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4404) | 同一个会话级版本/请求槽覆盖交互、切屏、保存与退场；检查异步结果和忙状态清理、绿勾计时和有效选窗成功/失败。 |
| [CaptureOverlayController.swift：`startPinAnnotation`](../Sources/AirSnipApp/CaptureOverlayController.swift#L354)、[`startStandaloneImageEdit`](../Sources/AirSnipApp/CaptureOverlayController.swift#L413)、[`triggerRecaptureSelfUI`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4374)、[`triggerLongshot`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4583) | 像素准备失败能报告并保住原图/草稿，不使用备用底图假装成功。 |
| [AppMain.swift：`startScreenCaptureOverlay`](../Sources/AirSnipApp/AppMain.swift#L558)、[`triggerPinOrRestore`](../Sources/AirSnipApp/AppMain.swift#L624)、[`startPinAnnotation` / `startStandaloneAnnotateSession`](../Sources/AirSnipApp/AppMain.swift#L672)、[`triggerSelectionTranslation`](../Sources/AirSnipApp/AppMain.swift#L513)、[`makeSessionCoordinator` 的结束回调](../Sources/AirSnipApp/AppMain.swift#L743)、[`saveImage`](../Sources/AirSnipApp/AppMain.swift#L756)、[`makeLongshotSession`](../Sources/AirSnipApp/AppMain.swift#L779) | App 侧按显式状态和操作身份启动、接纳、清理；空快照与失败分类；必要入口补抓屏守卫；保存成功反馈延后；长截图回调核验所属。 |
| [PinWindowController.swift：`restoreAfterSettings`](../Sources/AirSnipApp/PinWindowController.swift#L163)、[ClosedPinHistory.swift：`restoreOnQueue`](../Sources/AirSnipApp/ClosedPinHistory.swift#L262) / [`askMain`](../Sources/AirSnipApp/ClosedPinHistory.swift#L319) | F3 的两个主线程接纳闭包先检查资格，含不可读条目分支；维持已有排序和复制身份。 |
| [SystemServices.swift：权限引导](../Sources/AirSnipApp/SystemServices.swift#L65)、[`saveImage`](../Sources/AirSnipApp/SystemServices.swift#L707)、[保存失败 `alert.runModal()`](../Sources/AirSnipApp/SystemServices.swift#L766) | 权限失败和普通错误分流；保存返回明确结果，多层模态返回后复核资格，并可注入保存失败提示。保留贴图和长截图现有保存边界。 |
| [LongshotOverlayController.swift：`releaseSessionResources`](../Sources/AirSnipApp/LongshotOverlayController.swift#L186)、[`toggleAutoScroll`](../Sources/AirSnipApp/LongshotOverlayController.swift#L216)、[滚轮监听](../Sources/AirSnipApp/LongshotOverlayController.swift#L477)、[`startSessionLoop`](../Sources/AirSnipApp/LongshotOverlayController.swift#L503)、[`captureLiveFrame`](../Sources/AirSnipApp/LongshotOverlayController.swift#L590)、[`followManualScroll` 中的获权重建](../Sources/AirSnipApp/LongshotOverlayController.swift#L938)、[`undoLastSegment` 和导出](../Sources/AirSnipApp/LongshotOverlayController.swift#L1038)、[`LongshotControlBarView.body`](../Sources/AirSnipApp/LongshotOverlayController.swift#L1291) | 确认成果不随源重建重置；先判断失权再分类取帧故障；禁用续截/授权，状态词不挤出按钮，撤销作废待确认步；准备成图成功后才退场。 |
| [SmokeTestRunner.swift：`runWindowCaptureChecks`](../Sources/AirSnipApp/SmokeTestRunner.swift#L12)（[`capture` 夹具](../Sources/AirSnipApp/SmokeTestRunner.swift#L35)） | `--window-capture-self-test` 经 `startWithSnapshots`（或同一个注册入口）创建并登记画布，再从会话找到画布投递按下/松手/Return，结束时走会话清理。不能只构造 `OverlayScreenController` 留空 `screenControllers`，否则第 2 节会把真实取帧结果丢弃。保留真实窗口、透明角、阴影、手动框选、OCR 和长截图的烟测边界。 |

### 自动化注入点（内部）

- **S1/S2 保存：** 复用 `chooseSaveDestination`，加可控的原版写入和「保存失败」提示执行点（生产默认仍用 `alert.runModal()`）。夹具可计数或模拟提示/面板内重入，走真实保存失败分支和二次身份守卫，不必用真实弹窗等人点击。
- **L1/L3 长截图：** 独立注入录屏、AX 权限预检，以及帧源创建/重建和自动滚动、位置恢复操作（如 [`LongshotCaptureSource.postScroll` / `restorePosition`](../Sources/AirSnipApp/LongshotCaptureSource.swift#L238)）；保留 `FrameReader`/可挂起取帧。测试能控制首帧、滚轮发送、确认帧及重连，不需要真实 TCC、AX 操作或系统滚轮。注入帧数据不跳过权限预检和结果分类。既有六个使用 `FrameReader` 的用例（`testSaveDiscardsLateFrame` / `testSaveDiscardsLateErrorWithoutRetrying`、`testCancelDiscardsLateFrame` / `testCancelDiscardsLateErrorWithoutChangingHint`、`testKnownTargetWaitsForLiveFrameBeforeExporting` / `testKnownTargetCanCancelBeforeLiveFrame`）显式注入「授权」，保留其不依赖真实 TCC 的性质。

## 回归验收矩阵

实施时优先走生产画布、会话入口与输出交接，不以改变私有字段代替用户动作。保留 [`testSaveCancellationRestoresOnlyTheCurrentCanvasAfterDialog`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L849) 的回调参数和光标断言，以及 [`testCancelledSaveRestoresTheCanvasWithoutThePendingColorCopy`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L820) 的假时钟断言。对 [`testLateCallbacksAndIsolatedCaptureCannotWriteIntoAReplacementSession`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L943) 等迟到选窗测试，用 continuation 确认请求发出，交付之后等待**原任务越过接纳/丢弃与清理的完成信号**（例如异步任务结束门闩），再检查旧/新会话；作废已主动清掉 `isCapturingIsolatedWindow`，轮询此标记会空转假通过，回传测试帧本身也不证明处理完。保存、长截图同样通过受控操作/回调同步，不靠固定 sleep 猜时序。

所有用例使用独立命名粘贴板（或输出记录器）、临时配置和保存目标、可控快照/权限返回值；不读写 `NSPasteboard.general`，不重置真实授权或改用户配置。以下是实施后的验收，不是本规格宣称已经跑过的结果。

| ID | 操作/注入 | 必须观察到 |
| --- | --- | --- |
| R1 | 普通截图、孤立窗口、窗口化贴图、全屏贴图及独立长图标注中，各放一段文字和覆盖已知像素的有效模糊。注入整图失败；再注入模糊生成失败而外层位图本可成功。经完成/复制、保存/另存为、适用的贴图或应用修改动作触发，覆盖工具栏和画布快捷动作。 | 两类失败都无发布、无写盘、无另存为、无新贴图或替换、无结束回调，遮罩仍可见；警告一次。文字内容和已提交历史在，能撤销、继续编辑并成功重试。 |
| R2 | 提交真实内联文字或序号后令输出失败；用空文本、成图外模糊、未达尺寸模糊验证无绘制项；用非整数 `pixelsPerPoint` 让合法模糊贴右/下边（含 1 ULP 投影误差）；最后单独让窗口阴影生成失败。 | 正常提交只发生一次，失败本身不改变撤销/重做；不要求恢复原生 IME 状态。无绘制项不被误报，贴边走有效像素交集而非误报失败；零标注直出，阴影失败仍输出已合成图。 |
| R3 | 有普通标注的画布调用 OCR，并从允许长截图的选区进入长截图；用记录器接收交付即可。 | 仍用既有的原始画面/初始裁片，没有借用带标注合成结果，也没有把旁路算作打码输出。 |
| W1 | 挂住窗口请求 A。分别开始新框选（只按下也算）、在另一遮罩操作、开始内联编辑、另存为后取消、显式退场；再交付 A 的成功、普通失败、失权失败。 | 对每种作废原因和结果，A 不改新选区/底图/文档或下一会话，不提示、不取消，也不刷新其光标。仅鼠标悬停跨屏不作废。 |
| W2 | A 作废后在同一会话发起 B，在 B 挂起时才返回 A；再返回 B，目标可相同。另在真实会话中注入已授权但无法构造窗口像素缓冲，运行登记画布的窗口烟测。 | A 不能清 B 的忙状态或触发权限动作；B 才能提交一次并释放自己的槽。有效转换失败只提示一次，不静默返回、不输出桌面裁片；有效失权不追加权限弹窗。 |
| W3 | 沿用 [`testWindowSnapCompletingDuringColorConfirmationKeepsTheSelectionOpen`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L753)，分别在同屏裸 `C` 的 0.5 s 内完成选窗成功/失败，失败前保持授权；再挂起旧屏请求后跨屏裸 `C`。验证连发、移动、新按键续期、`Shift+C`、选窗态 `C`、写板失败和过期定时器。 | 同屏请求仍有效：成功接纳选区，失败清绿勾并警告，均不再被旧计时器关窗。跨屏先作废旧请求，晚到不改新屏或清新绿勾。三种立即终止分支不等计时且作废请求；连发和移动不写板/续期。 |
| S1 | 快存成功；快存路径失败转另存为后分别确认、取消、再次失败；显式另存为和「保存前询问」分别跑取消及成功。借注入点在快存、面板和失败提示中投递已取消的绿勾计时器。 | 只有实际成功且身份仍匹配时才终止、更新偏好并按设置提示；失败/取消回到同一遮罩和撤销历史，不恢复绿勾；最终失败提示一次。按 §3.2 传合并后的对话框标记，普通保存不写剪贴板。 |
| S2 | 在选位置/保存失败模态中投递热键、菜单、贴图标注和 F3；包含 `if:` 先获准、读取后以 `nil` 进入 `accept:` 时已保存中的 F3。再从既有关闭路径结束旧标注会话、打开另一会话，令旧选择器返回位置或取消；也交付一个已替换的长截图回调。 | 保存中不替换或重聚焦隐藏遮罩；被拒 F3 不删不可读记录、不弹其警告、不消费复制身份，completion 结束。旧选择器不能写未提交文件、复原遮罩、改贴图/偏好、发成功提示或清新会话；旧长图回调无副作用。 |
| L1 | 失权发生在首帧前、一帧已确认但零段、多段、或获 AX 授权重建源等待替换帧时。分别注入启动预检、空帧、取帧错误（含 `targetChanged`）；投递排队滚轮、Space、授权入口、迟到帧及后来变成授权的状态。 | 仅从未确认时退出且无输出；其余只用确认成果，重建不挡住导出。长警告锚在控制窗，控制栏状态短且保存/取消可用；授权标记清除，续截/授权操作无效。确认画布不被迟到帧改写；仍授权的目标/取帧故障不误报失权。 |
| L2 | 多段确认成果分别注入画布导出和最终图像创建失败；在仅可操作成果和正常会话各做一次，再让下一次导出成功。 | 不退首屏、不出保存面板、不发布、不发结束/取消；长警告走 Toast，状态栏不溢出。画布、预览、面板保留，重试交付完整确认内容；回调时面板已退场，恰好一次。 |
| L3 | 通过注入的自动滚动/重连源发送滚轮并挂起确认帧。按 Space 后分不撤销与撤销（控制栏/快捷键，有段/无段），再交付原帧/错误，最后按继续。 | 不撤销则确认当前步一次、不发下一步。仅有待确认步也能按撤销；迟到结果不入图、不变提示或任务句柄。继续先核实位置，成功才续截；失败保留成果。 |
| A1 | 模拟初始未授权、抛错后失权、空结果后失权、仍授权时抛错或返回空快照、取消或过期。抓屏等待/模态引导期间分别触发重复抓屏、F3、贴图标注、独立编辑和选中文字翻译。 | 空快照也有正确错误分类；欠权限只显示一次既有引导，普通失败不进入权限指引，取消/过期无提示。重入不启动第二份提示或会话。 |
| C1 | 保留[普通截图复制动作](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L61)及 [`testLongshotCopySaveAndCancelAndOrdinarySave`](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L116)。长截图夹具经 App 的同一会话登记入口后再调用导出，可保持未启动（避免真实 TCC）。 | 合成成功仍先退场再同步发布；成功的图片复制板版本恰好 +1，返回后不改写。长截图保存取消仍留本次复制，无「已复制」和「已保存」。普通文件保存不复制。 |

验收先跑上述定向测试，再跑项目现有全量回归；真实输入法和跨屏交互若另行人工验证，使用独立测试环境。不把 GPU、内存峰值、量化速度或新版提示外观列为 Batch 1 的通过条件。

## 撤回正在等待的窗口图

同屏或跨屏右键均先撤回未完成的窗口请求，不必等待即可重选。迟到的成功、普通错误或失权结果不补图、不提示、不退出，也不能覆盖后来选好的区域。仍有效的请求沿用原规则。
