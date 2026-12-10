# 截图流畅度 Batch 3：大图剪贴板、长图编码复用与光标采样规格

**状态：Batch 3 已实施，M1–M2 实机观测留待 Batch 4 合并后统一执行。** 本批实施基线为 `aa4543b`；下文历史行号以 `15f9c64` 为锚点，查阅当前实现请按符号名定位。**硬前置顺序：[Batch 1](capture-safety-batch1-spec.md) → [Batch 2](resource-budget-batch2-spec.md) → Batch 3。** 前两批须依序合入并验收：本批消费 Batch 1 的状态/请求守卫和 Batch 2 的局部像素源、提交门、回收/清理，不引入绕行路径。

## 问题与目标

| 问题 | 基线证据 | 本批结果 |
| --- | --- | --- |
| 超大图在主线程编码原 PNG 后，还运行量化与候选 PNG 的完整性校验 | [双开关后无尺寸分流](../Sources/AirSnipApp/SystemServices.swift#L424)、[剪贴板 helper](../Sources/AirSnipCore/ImageCodecs.swift#L441)、[完整性校验](../Sources/AirSnipCore/ImageCodecs.swift#L465) | 实际交付图严格大于 6,000,000 物理像素，跳过后两步；常规图与门槛相等的图仍可量化。 |
| 页面长截图保存先为剪贴板编码一次，又在文件保存中编码原 PNG | [长截图保存回调](../Sources/AirSnipApp/AppMain.swift#L802)、[文件原 PNG 编码](../Sources/AirSnipApp/SystemServices.swift#L674)、[不启用压缩的写入](../Sources/AirSnipApp/SystemServices.swift#L702)；[另存为模态调用](../Sources/AirSnipApp/SystemServices.swift#L908) | 同一回调最多一次应用侧原 PNG 编码。最终格式为 PNG 才复用原字节；模态期间不持有整份 PNG 内存。 |
| 一次鼠标移动先按事件坐标更新，再按系统位置刷新；每次更新可能扫描三次窗口，绘制还重新查栈 | [移动入口](../Sources/AirSnipApp/CaptureOverlayController.swift#L3195)、[系统指针与第二次更新](../Sources/AirSnipApp/CaptureOverlayController.swift#L303)、[旧/新前窗与深度解析](../Sources/AirSnipApp/CaptureOverlayController.swift#L3177)、[绘制端再次找栈](../Sources/AirSnipApp/CaptureOverlayController.swift#L1480) | 同一移动最多一次实际指针采样、一次候选遍历、一次光标设置；绘制复用结果。基线的两条更新链在坐标都改变时可共扫描六次，绘制端扫描另计，并非每次都是六次。 |
| 快速甩鼠后悬停还在旧位置，点击直接用了旧窗口或旧 Tab 深度 | [松手先取悬停缓存](../Sources/AirSnipApp/CaptureOverlayController.swift#L3745)、[Tab 按缓存坐标两次遍历](../Sources/AirSnipApp/CaptureOverlayController.swift#L3917) | 单击用按下事件自身坐标和该位置的命中层；亚阈值移动仍是这次点击，松手只用来确认手势及更新悬停。 |

### 共同不变量

- **同步单次发布。** 已有可交付图像时，普通截图、长截图复制、长截图保存附带复制、贴图复制使用同一个发布点。原本需要退场的先完成退场再发布；贴图单纯复制不退场。在 `@MainActor` 内先选好真实内容，再清板一次、写一个对象一次。无外部写入时成功返回 `changeCount` 恰好 `+1` 且数据立即可读；失败最多改变一次，准备对象失败为零次。已清板而写入失败不补写、不回调成功、不提示成功。返回后没有待发布的内容。不写旧改写标记，不用延迟 provider；F3 继续读取匹配的旧标记和复制身份，主动再复制同一图片仍是新操作。
- **原 PNG** 是当前最终成图 `CGImage` 经现有 PNG 编码器、缩放/DPI 与色彩策略生成的一份完整未量化 PNG。它不是未标注屏幕图、量化后的发布字节或后续文件优化产物。维持 Batch 1：应绘制的标注合成失败不能发布原屏图；窗口请求结果仍按会话和选区代号验收；普通保存失败/取消恢复原编辑；已有确认成果的长截图不因导出失败交付首屏。Batch 3 只改成功成图后的输出准备及遮罩输入路由。
- **复制和文件保存彼此独立。** 长截图保存只顺带复制一次，无「已复制」提示；保存成功才按原设置提示「已保存」。选位置取消、写盘失败或另一个应用改写剪贴板，都不重放或撤销之前的发布。普通文件保存和贴图的文件保存不新增剪贴板写入；长截图单纯复制不使用第 2 节文件暂存。

## 1. 剪贴板超大图快路径

1. 使用**实际要发布的最终 `CGImage.width × CGImage.height`**，单位为物理像素。先检查 `width > 0 && height > 0`，再用带溢出检查的乘法（或等价整数除法）；非正尺寸或无法安全计算均不进量化。不按点尺寸、屏幕倍率、图像方向、视口大小、PNG 字节数或长截图来源判断，不缩放、不裁切、不改档位；阴影/边距计入最终像素。
2. 按有效倍率生成原 PNG（长截图保存可提供第 2 节的原 PNG）。6M 门槛和双开条件在调用 [`clipboardPNG`](../Sources/AirSnipCore/ImageCodecs.swift#L441) **之前**判定，不能等进函数体：默认参数会先求值 `resolveHelperBinary`，也可改用只在准入后求值的内部 resolver。严格 `> 6,000,000 px` 直接发布原字节，不解析 helper、不建量化目录、不启动 `pngquant`，也不对原 PNG 跑候选的 ImageIO 二次读或 CRC/逐行验证。只信任本应用编码器交付的原 PNG，不直接信任外来或从板回读的字节。原 PNG 仍需编码并同步交付，不承诺整个复制小于 500 ms。
3. `≤ 6,000,000 px` 时，`smartPngCompression` 与 `compressClipboardPng` 均开才尝试一次 `pngquant --speed 11`；任一关闭不尝试。沿用复制开始时的开关/质量快照及缺省值；视觉无损档仍省略 `--quality`，均衡 `65-90`，高压缩 `45-75`。500 ms 防御预算从尝试启动 helper 起按单调时钟计，仍不是原 PNG 编码、候选校验或整次操作的限时。保留 Batch 2 的后台监督/回收，不延长同步等待、也不借回收回写剪贴板。
4. 小图量化须期限内成功退出、产生严格更小且通过现有完整性验证的候选才采用；尺寸、有效 DPI/pHYs、CRC/栅格等校验**不因本批降低**。helper 不可用/超时/错误、质量不满足、输出损坏、等大或更大均发原 PNG。静态或重放 helper 输入是同一原 PNG；不走 `oxipng`。任何图片原 PNG 准备失败只走既有 `NSImage(cgImage:size:)` 兜底一次，无量化；写板失败不属于编码兜底，始终不进行第二次发布。
5. 所有这些入口统一 `effectiveScale = max(1.0, scale.isFinite ? scale : 2.0)`：先处理非有限值再钳位，不能由 `max(1.0, .nan)` 提前得到 `1.0`。原 PNG、长图各实际文件格式、候选匹配与 `NSImage` 兜底都使用同一有效值。沿用 [`dpiForBackingScale`](../Sources/AirSnipCore/ImageCodecs.swift#L778) 的 `DPI = 72 × effectiveScale` 与 PNG `pHYs` 取整；兜底为 `width / effectiveScale × height / effectiveScale` 点。颜色/透明度不分流，不引入新转换、ICC 改写或透明度合成；大图用同一原 PNG，不声称量化本身逐像素无损。
6. 具体边界：`2880×1800 = 5,184,000`，双开时仍进入同步量化；`2400×2500 = 6,000,000`，仍尝试；`1200×6000 = 7,200,000`，直接原 PNG。尺寸策略只服务**图片发布**，不应用到后台文件压缩或其他 PNG 使用者。文件即使压缩开，也不借用剪贴板量化结果。

### 对已有剪贴板规格的增量修订

[ADR 0004](adr/0004-publish-clipboard-images-once.md) 的同步单发、真实数据、无异步回写和读旧标记约定不变，不改 ADR。实施 Batch 3 时，在 [clipboard-image-publication-spec.md 的「最终图像的选择」](clipboard-image-publication-spec.md#最终图像的选择)中替换「双开即量化」为「双开且物理像素数 `≤ 6,000,000` 才量化；`> 6,000,000` 直发原 PNG 并跳过候选校验」；在[入口时序](clipboard-image-publication-spec.md#入口、时序与反馈)补记页面长截图保存的同次原 PNG 复用和另存为持有约束；在[回归矩阵](clipboard-image-publication-spec.md#回归验收矩阵)更新开关/大图行，加入门槛边界、文件格式、编码计数和内存用例。保留[原实测表](clipboard-image-publication-spec.md#实测与选型依据)为历史数据，说明 `1200×6000` 当时的量化耗时不是新策略的耗时，也不把每次压小当作常规图的通过条件。该修订仅改变新策略；历史实测表及 ADR 保持原样。

## 2. 页面长截图保存：同次原 PNG 复用

### 2.1 单次准备与共享接口

- 复用只由 [`makeLongshotSession.onFinishSave`](../Sources/AirSnipApp/AppMain.swift#L802) 在 Batch 1 通过 `activeLongshotSession === ls` 验收并解除引用后创建。此时长截图已经结束，Batch 2 已释放旧面板/画布；操作只持不可变 `CGImage`、物理尺寸及第 1 节的 `effectiveScale`（基于成图倍率，不按对话框所在屏重取），活到保存结束。普通保存/贴图保存或长图单纯复制不创建此载体。
- **把唯一原 PNG 直接编码到操作私有暂存文件。** 与内存 PNG 共用 ImageIO 的图像提交、DPI、颜色、属性和封装成功判定，只换目的地。每次操作用随机私有目录（`0700`）及私有文件（`0600`）；仅登记 `CGImageDestinationFinalize` 成功、非空可读的普通文件，内容随后不变。快存也用同一载体，为默认目录写失败转对话框保留原字节；不留全份内存副本。是否暂存与 6M 门槛无关。
- **先发布，再走保存。** 在显式 `autoreleasepool` 内把同一原 PNG 普通读取为 `Data`。读到非空原字节才按第 1 节原样或量化后同步发布；读取失败或空数据都算原 PNG 不可用。原字节、候选字节、`NSPasteboardItem` 和兜底 `NSImage` 等应用侧引用在进入保存流程前释放，不把 URL 或数据提供器交给剪贴板。不可用直接走兜底、不为复制再编码；载体另行区分「编码尚未尝试」和「已尝试」，供最终文件写出决策。
- **文件交付接 Batch 2 §5.2 的 `PNGSource`。** 最终实际格式为 PNG 才传入已编码文件 URL，交付本次原字节，不写剪贴板量化产物。同卷可移动或 clone；移交用户路径前调整为普通新存文件权限（遵循原保存规则/umask），覆盖时沿用原目标权限，不把私有 `0600` 误带到用户目标。跨卷或不能直接移交时，`PNGSource` 路径**先在短提交门外**按有界块复制到目标同卷私有临时文件，再进门原子交付；不整份读回 `Data`，不在门内复制。失败不消费还可能用于另存为的源。JPEG/WebP 仍用 `CGImage` 按最终格式编码，不解码暂存 PNG、不写假后缀。
- **后续优化只看落盘文件。** 原版成功原子落盘即算保存成功；按最终文件选项及 Batch 2 常规最多 2 路/合计 `256 MiB`、空闲允许一个超额独占、15 s 总期限与目标版本判定是否优化。后台只持已落盘路径/票据，不持复用载体、位图或 PNG `Data`；不应用 6M 门槛。文件策略保留 `pngquant --speed 1` 加 `oxipng -o max` 及私有原版无损降级，至多一次最终替换；与剪贴板的开关/质量快照独立，不互相回填或重写剪贴板。

### 2.2 逐分支路由、失败与资源释放

| 进入或结果 | 必须行为 |
| --- | --- |
| 允许立即保存（未要求对话框，且 `askBeforeSave == false`），最终 PNG | [快存格式解析](../Sources/AirSnipApp/SaveOperations.swift#L98)先决定实际格式和扩展名。首选 PNG 或首选 WebP 且**任一物理边 > 16,383 px** 自动回退 PNG，均用同一份已准备原 PNG。WebP 回退不做可能改动像素的智能压缩；普通 PNG 仍按文件设置优化。 |
| 快存 JPEG / 可编码 WebP | `JPEG` 或两边均 `≤ 16,383 px` 的 WebP 从 `CGImage` 编码一次；暂存 PNG 只为已发生的复制和可能的失败转另存为保留，快存成功就清理。 |
| 强制另存为、保存前询问，或快存失败转另存为 | 已经尝试同步发布，不弹「已复制」。在[选择器调用](../Sources/AirSnipApp/SystemServices.swift#L738)及保存错误模态提示前，应用持有的整份原 PNG/量化 PNG `Data` 和发布对象已释放。只持原 `CGImage`、元数据、本次暂存文件引用；不留打开的暂存 FD、旧长图/面板/会话或跨模态锁。系统剪贴板及文件缓存不属于应用留存的副本。 |
| 对话框确认为 PNG | 用该操作自己的原字节提交，不受面板打开期间外部改板、另一次保存或剪贴板中闲置内容的影响；不重读两种剪贴板开关。实际写盘采用面板最终的文件压缩开关与档位。 |
| 对话框确认为 JPEG / WebP | 文件从原图按所选格式编码。显式选超限 WebP 在写入前报告[统一的尺寸错误](../Sources/AirSnipCore/ImageCodecs.swift#L736)，**不**把 PNG 偷写进 `.webp`，也不创建目标目录暂存；用于重试的本次原 PNG 按 [Batch 4 #13](polish-stability-batch4-spec.md#13文件后台保存先保草稿再等磁盘) 保留到成功或明确放弃。 |
| 对话框取消或最终写盘失败 | 不新增或撤回发布，不发成功提示、不更新偏好。按操作所有权清理暂存。快存失败仍可转同次另存为；最终文件错误走原保存失败反馈，不改变普通编辑会话的身份/取消恢复规则。 |
| 原 PNG 准备失败 | 私有暂存创建失败等情况尚未调用编码器：发布走原尺寸 `NSImage`；若最终要 PNG，取得私有位置后可首次尝试编码，结果用于同一快存/另存为。编码已失败或读取已备文件失败：发布也只用 `NSImage`。保存可复用曾读取失败的同一文件，但先重新核验为本次已完成的普通文件、**非空且可读**，否则走正常保存错误/快存转另存为，不能交付 0 字节损坏文件。已调用过编码器就不重编码、不从板补图；这些故障都不阻止 JPEG/WebP 使用原 `CGImage`。 |
| 准备好的 PNG 成功但发布对象/写板失败 | 保存仍按最终格式进行。PNG 可复用这份有效源；剪贴板不重试、不改写、不报复制成功，也不会把文件写成功当作剪贴板成功。 |

- 暂存归本次操作的 RAII 清理：提交原 PNG、终局失败、取消或确认其他格式时释放句柄，删除剩余的所属临时文件；不删已提交目标或他次文件。本模块向 Batch 2 §6 启动孤儿清理器登记长图私有目录前缀（如 `isnip-longshot-png-`）、可定位的根/归属；目标同卷准备目录也按 §6 登记。异常退出后仅清注册且无主的目录，不加轮询。**不读取系统剪贴板作为保存输入，不建跨操作 PNG 缓存，不把整份编码字节放进待执行闭包。**
- 调整 [AppMain 的保存配置与结果处理](../Sources/AirSnipApp/AppMain.swift#L756)和 [OutputService 保存入口](../Sources/AirSnipApp/SystemServices.swift#L707) 时，要把该原 PNG 载体与既有「快速写失败 → 另存为」作为同一次操作贯通；`NSSavePanel` 返回才知道显式选择的最终格式（[取回格式和文件设置](../Sources/AirSnipApp/SystemServices.swift#L913)），不按打开前的 `lastSaveFormat` 错拿或提前销毁源。本文中的「一次 PNG 编码」计应用调用原 PNG 编码器的次数，不把剪贴板系统接管的格式转换或 helper 量化算成该调用；只有 PNG 编码尝试本身才能把「尚未编码」消费成「成功/失败」。

## 3. 遮罩的单次采样、候选共享与点击坐标

### 3.1 每个移动只有一个输入和一个结果

1. `mouseMoved` 的事件窗口只证明消息来自**本会话仍可见的遮罩**，不决定实际指针在哪。合资格的投递由协调器同步只读一次当前 `NSEvent.mouseLocation`，沿用 [`overlay(at:)` 全局 → 窗口 → 翻转画布](../Sources/AirSnipApp/CaptureOverlayController.swift#L287) 的路由；不先套用 `event.locationInWindow`。用该移动事件的修饰键。来自 A 的旧移动、指针已在 B 时，仅向 B 路由（非 key 也可）；没有合资格画布则不设置光标，不按事件点补选。悬停目标变化（含变为 `nil`）时清旧画布 `hoveredItemID`、`hoveredResizeHandle` 和已显示的 tooltip，取消并清空 `tooltipTask`，不让迟到任务重新显示提示；仅为消掉旧瞬态做必要的局部失效，不扫描旧画布候选。悬停目标不同于 Batch 1 的交互画布；这些变化不推进请求版本。系统位置样本用于悬停，不决定点击。
2. 更新单一目标的 `cursorPoint` 和悬停状态；需要窗口命中时最多遍历该画布的冻结候选 **一次**。用上一份结果缓存的前窗身份，不重扫旧坐标。缓存键须匹配画布、源代号、坐标、模式及影响命中/投影的选项；`trackPointer` 不能仅以 `pt != cursorPoint` 作守卫（拖拽会先写 `cursorPoint`，同点也可能刚换源、布局或模式）。完全相同的有效快照才可零扫描；无候选需求（已有选区、无屏幕候选源、或非选窗且吸附关闭）也零扫描。不查新系统窗口列表、不让双屏都跑 resolver。
3. 单次结果含前窗身份、当前候选、有效层号与 `hitCount`，以及高亮/pill 的信息。**初始化就填完整快照**，直达选窗有多层命中时首帧即显示 `1/n`，不等首次移动或绘制补查；单层保持原样。选窗保留同点命中栈 Z 序；普通吸附只需首个命中，不构建整份数组。`draw` 只消费摘要（含 `k/n`），不重新采样或查 `candidatesContaining`；光标手形、高亮、标题和层信息来自同一快照。冻结源替换/自截图、候选版本、选区建立/清除、模式/吸附设置、坐标映射变化均在适用的同步入口作废/刷新，不由绘制补救。深度意图按画布保留，不从旧屏继承。
4. 目标画布每次移动更新一次工具栏/手柄/提示悬停，至多提交一次必要的重绘失效。在未选区的跟随预览中，**不显示跟随放大镜（即 `windowPickerMode == true`）且候选、几何、标题、层号/层数都未变时，才可跳过整罩重绘**。普通吸附、`windowSnap == false`、直达 OCR 或长截图，只要还显示放大镜，就按移动/取样刷新，即便候选没变或为空。有选区仍按悬停、提示计时到期、布局和标注变化重绘；不动原 400 ms 提示计时。移动不强制 `displayIfNeeded()`/`draw`，交互布局边界仍可用 `displayCursorHitRegions`。
5. 在同一轮用已解析的目标和位置做所有权检查，沿用拖拽与悬停优先级；不得回调会重新采样/选窗的通用入口。合资格的移动至多一次 `NSCursor.set()`，不合资格零次。不得靠跨事件的「上次设过这种光标」缓存跳过必要刷新（AppKit 可在期间接管）。AppKit 独立投递的 `cursorUpdate`、焦点/激活、修饰键和松手仍是合法刷新原因，不和移动事件强行合并或延时。已退出/失效的会话或 Batch 1 的保存中状态不能因为新入口再取得光标控制权。

### 3.2 Z 序、Tab 与点击

- **候选规则不变。** 普通和 OCR/翻译吸附依旧要求 `windowSnap`，若首个命中是最大化类窗口则不穿透去选其后的窗口；直接长截图吸附保持其允许最大化前窗的规则。只有 `windowPickerMode`（直接选窗入口或 Space 切入）保留全部命中并支持深度，允许最大化前窗且不受普通吸附开关禁用。沿用 [`WindowSnapResolver` 的 Z 序/遮挡语义](../Sources/AirSnipCore/AnnotationModel.swift#L117)，不改候选坐标裁切、显示顺序或 `Option` 反转阴影（按原来的松手修饰键）。
- **Tab 用当前交互位置。** 仍仅在既有无原生编辑、无选区的选窗键盘分支响应；在本会话实际指针所在、当前也具备选窗资格的画布取一次位置/栈（允许复用完全相同的有效快照，不用过时的 `cursorPoint`）。同一画布/候选源/选窗模式且最前窗相同，沿用先前深度意图；前窗变、在本画布移到无命中处、源或模式改变时从最前层重置。命中数 > 1 时 Tab +1、Shift+Tab −1，以非负取模得到有效序号。最前窗未变但后面的列表变了，保留深度意图、用**新栈**取模选取，不保留旧候选对象。Tab 一次得到栈后直接算新深度，不扫描第二遍；没有命中时不借用其他画布的深度。Space 切模式、Delete 回到选窗等入口明确更新/重置对应状态；不给原生编辑器新增吞键规则。
- **`C` / `Shift+C` / `Space` 跟实际指针。** 无原生编辑接管、无拖拽锁时，画布快捷键从协调器读取当前实际指针一次，在本会话可操作且合资格的画布上用本地坐标执行；不使用事件窗口的旧 `cursorPoint`。找不到合资格目标不向旧屏写板、闪绿勾或切模式。裸 `C` 的连发先忽略，不视为切屏；真实跨屏按键先按 Batch 1 作废旧屏请求及绿勾，再按目标画布的当前模式与 Batch 2 局部取样处理。仅跨屏移动不算切屏。同屏裸 `C` 成功仍不作废在途选窗。保留起拖画布的拖拽锁、既有 Space 按住/跨窗松键解锁及原生编辑按键行为。
- **两处 `.creatingSelection` 都绑定按下点。** 包括未选区，以及点击已有**未锁定、无标注选区的外部**（未命中优先的工具栏、原生输入、手柄等交互）开始新框选的分支。把左键按下事件 `locationInWindow` 一次转换到事件画布，按该点候选栈解析一次；第二处不能因旧选区仍在而跳过点击解析。比较该画布有效的前窗/深度意图，按前述规则保留或重置；不得用缓存的 `hoveredWindowCandidate` 或系统最新全局位置替代按下点。工具栏、原生输入区和既有双击全屏分支不走此解析。
- **绑定必须早于激活。** 在 `mouseDown` 应用 Batch 1 的手势/版本守卫、建立手势后，用按下点及激活前有效的深度解析并绑定候选或「未命中」、模式及会话/画布/源版本，再调用 [`focusWindow()`](../Sources/AirSnipApp/CaptureOverlayController.swift#L676)；或在绑定完成前抑制 `onBecomeKey` 触发的悬停刷新。否则切 key 时的当前指针样本可先重置深度，令快速甩鼠选错窗口。按下不抓图；激活后的悬停更新不得回写点击绑定。
- **松手未达阈值才按按下点选窗。** 两处入口都只用绑定候选走既有动作：普通吸附、直接/临时选窗的孤立抓取，或 OCR/长图选区交付；所以已有无标注选区外的轻点仍能点选窗口，未命中不抓旧窗口。原阈值 `5 pt`（选窗）／`3 pt`（其余）；`mouseDragged` 必须锁存 `moved`（前次已移动或本次达到阈值），第一次达到门槛即丢弃点击绑定，拖回也不恢复。亚阈值移动即使离开原背窗也不改目标，保留 [`testDirectWindowClickAndSubthresholdDragUseTheCurrentDepthAndRefreshOnCapture` 的 4 pt 回归](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L236)。模式/源变、明确改变 Tab 深度、会话退出或手势替换时作废绑定，不因此解除仍有效的拖拽锁。
- **松手单独刷新悬停。** 先清拖拽，再按既有「当前指针与事件释放位置在同一合资格目标」规则用释放位置重算光标/悬停，不借用按下候选，也不因事件来源屏限制跨屏释放；失去资格则不强设旧样式。菜单/模态可能在松手回调中改变指针，返回按当前实际位置走生命周期刷新。异步选窗提交成锁定选区后也仍有同步刷新；原请求是否有效由 Batch 1 守卫负责，纯移动不推进其选区版本。

### 3.3 不改变的光标所有权和优先级

- 保留[现有光标所有权](capture-overlay-cursor-spec.md#统一光标规则)：两块 `NSTrackingArea` 分别处理 `[.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect]` 和 `[.cursorUpdate, .activeInActiveApp, .inVisibleRect]`。`mouseExited` 只清旧预览，不影响新一次指针采样确认的悬停，不触发采样或候选遍历；继续接收不带 tracking area 的系统光标回调。App inactive 仍可更新有效悬停和预览，不设光标、不激活应用；已经 key 的重新聚焦、成为 key/active 也要立即生效而不是等下一次移动。
- 先查会话、可见目标、应用 active、保存状态、模态/附加 sheet、原生菜单跟踪（含 `.eventTracking`）及实际 `ownsCursor`，再看拖拽，最后才看悬停。窗口化贴图透明边距让给下方界面，文字 `NSTextView` 与序号 field editor 在其命中区域保有原生 I-beam、选字和 IME；仍通过既有 `hitTest` 处理重叠的工具栏按钮。不得把窗口可见/键盘焦点等同拥有光标。
- 拖拽优先级不变：新建选区/标注及色板 SV/hue 为十字，移选区/标注为闭手，缩放保留起始手柄方向，圆角/曲线/工具栏按压为指向手。锁绑定起拖画布，指针跨屏仍锁；不向另一屏建选区或按其悬停决定样式，失去所有权仍让给系统。没有新 Carbon 键、事件 monitor、光标栈或 `resetCursorRects`。
- 无拖拽时严格按原首个匹配项：①工具栏可点击项指向手；②色板快捷色块指向手、色板其余区域十字；③未选区时专门选窗命中为指向手，其余（含普通吸附）十字；④已有选区 Space 张手；⑤未编辑文字时的选中标注缩放手柄、圆角、曲线、边框（对应缩放箭头／指向手／指向手／张手）；⑥ Ctrl/Cmd 命中顶层标注张手；⑦原规则命中的未锁定选区手柄或边缘为对应缩放箭头；⑧无工具且选区内可移动或命中标注张手；⑨可放文字处为放置 I-beam；⑩其余十字。不更改命中几何或大小。
- 退出后交还 AppKit，不强设箭头；保存取消、入场、单独聚焦、切屏/激活、内联提交/取消等仍同步按现状更新正确目标。页面长截图滚动阶段的独立面板和捕获监听不属于本节。

## 本批不做与实施顺序

- **Batch 1 是硬前置，不改正确性门槛。** 接用显式编辑/保存/终止状态、窗口请求代号及绿勾清理，保留严格合成、普通保存恢复、长图失权/导出与撤销规则。点击绑定只负责候选，不替代请求接纳守卫。
- **Batch 2 是硬前置，不改资源策略。** 使用局部像素源、`PNGSource` 短提交门和注册式启动清理，复用后台 helper 回收。不动历史预算、画布拼接/撤销、模糊计算或手动滚动调度；文件优化遵守 §2.1 的原版/单次替换和资源契约。前两批均验收后，先完成共享发布分流，再接入长图保存载体，最后改画布事件并跑整体验收。
- **提示 UI 独立**：沿用 `15f9c64` 已有反馈及 Batch 1 的清理规则，不等待其他 UI 改动。Toast 文案、样式、布局、动画或反馈时延不变，不新增提示/偏好控件。光标求值不换图标或优先级。只在实际实施 Batch 3 时按第 1 节同步更新原剪贴板规格；不改 ADR 或光标原规格。

## 源码与文档改动清单

下表列的是实施落点，不要求固定内部类型名。沿用现有内部发布/选位置注入，新增两处可控边界：W1 的 `pointerLocation`（生产默认读 `NSEvent.mouseLocation`，夹具能注入坐标并计数），C3 的 `NSPasteboardItem` 准备（在清板前注入 `setData` 返回失败，区别于既有写板注入）。都经过真实路由/发布守卫，不新增设置或全局缓存。

| 基线落点 | 实施内容 |
| --- | --- |
| [SystemServices.swift：`copyImageToClipboard`](../Sources/AirSnipApp/SystemServices.swift#L410)、[`NSPasteboardItem.setData`](../Sources/AirSnipApp/SystemServices.swift#L431)、[一次清板/写入](../Sources/AirSnipApp/SystemServices.swift#L438)、[复制身份与旧标记](../Sources/AirSnipApp/SystemServices.swift#L478)；[ImageCodecs.swift：`resolveHelperBinary`](../Sources/AirSnipCore/ImageCodecs.swift#L370)、[`clipboardPNG`](../Sources/AirSnipCore/ImageCodecs.swift#L441)、[候选校验](../Sources/AirSnipCore/ImageCodecs.swift#L465)、[逐行栅格](../Sources/AirSnipCore/ImageCodecs.swift#L542)、[500 ms 截止点](../Sources/AirSnipCore/ImageCodecs.swift#L596) | 门槛先于默认参数求值；统一倍率、拆开准备与单次写板。保留候选校验及旧标记读端。 |
| [AppMain.swift：`copyCapturedImage`](../Sources/AirSnipApp/AppMain.swift#L749)、[`saveImage`](../Sources/AirSnipApp/AppMain.swift#L756)、[`makeLongshotSession.onFinishSave`](../Sources/AirSnipApp/AppMain.swift#L802)；[LongshotOverlayController.swift：`finalizeSession` 交付](../Sources/AirSnipApp/LongshotOverlayController.swift#L1099)；[PinWindowController.swift：`copyToClipboard`](../Sources/AirSnipApp/PinWindowController.swift#L688) | 仅页面长截图保存创建 PNG 载体；先核验所属再处理，已结束会话不跨模态保留。保留发布时序、成功提示及贴图不关闭。 |
| [SystemServices.swift：`writeEncodedImage`](../Sources/AirSnipApp/SystemServices.swift#L661)、[快存格式](../Sources/AirSnipApp/SystemServices.swift#L719)、[快存失败转选择器](../Sources/AirSnipApp/SystemServices.swift#L734)、[选择返回与保存](../Sources/AirSnipApp/SystemServices.swift#L738)、[`chooseSaveDestination` 模态](../Sources/AirSnipApp/SystemServices.swift#L908)；[ImageCodecs.swift：DPI](../Sources/AirSnipCore/ImageCodecs.swift#L778)、[`encode` 格式分发](../Sources/AirSnipCore/ImageCodecs.swift#L816)、[`encodeWithImageIO`](../Sources/AirSnipCore/ImageCodecs.swift#L868) | 支持文件编码目的地；经 `PNGSource` 无损交接，跨卷先在门外复制，保留用户文件权限。像素字节不跨模态，清理按操作与 Batch 2 注册。 |
| [CaptureOverlayController.swift：`overlay(at:)`](../Sources/AirSnipApp/CaptureOverlayController.swift#L287)、[画布初始化](../Sources/AirSnipApp/CaptureOverlayController.swift#L859)、[追踪区](../Sources/AirSnipApp/CaptureOverlayController.swift#L908)、[`ownsCursor`](../Sources/AirSnipApp/CaptureOverlayController.swift#L937)、[`trackPointer`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3177)、[`mouseMoved`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3195)、[绘制层数](../Sources/AirSnipApp/CaptureOverlayController.swift#L1479)、[`hoverCursor`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3304) | 初始化完整摘要；单次采样路由，旧目标只清瞬态。绘制只消费摘要，保留原生所有权和优先级。 |
| [CaptureOverlayController.swift：`mouseDown`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3344)、[未选区入口](../Sources/AirSnipApp/CaptureOverlayController.swift#L3408) / [旧选区外部入口](../Sources/AirSnipApp/CaptureOverlayController.swift#L3555)、[`focusWindow`](../Sources/AirSnipApp/CaptureOverlayController.swift#L676)、[`mouseDragged` 阈值](../Sources/AirSnipApp/CaptureOverlayController.swift#L3598)、[`mouseUp`](../Sources/AirSnipApp/CaptureOverlayController.swift#L3717)、[`keyDown` 的 Space](../Sources/AirSnipApp/CaptureOverlayController.swift#L3902) / [Tab](../Sources/AirSnipApp/CaptureOverlayController.swift#L3917) / [拾色](../Sources/AirSnipApp/CaptureOverlayController.swift#L3964)、[`triggerRecaptureSelfUI`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4374)；[AnnotationModel.swift：`WindowSnapResolver`](../Sources/AirSnipCore/AnnotationModel.swift#L119) | 两处按下点先绑定再聚焦；阈值锁存；快捷键跟实际指针；复用 Batch 1 交互及请求守卫。核心 resolver 新增内部结果时保持现有公开语义。 |
| [clipboard-image-publication-spec.md：最终图像的选择](clipboard-image-publication-spec.md#最终图像的选择)及[回归矩阵](clipboard-image-publication-spec.md#回归验收矩阵) | **实施时**同步修订第 1 节所列条款；不改历史实测和 ADR 0004。 |

## 回归验收矩阵

自动化验收使用独立命名 `NSPasteboard`、隔离配置、临时目录和窗口快照夹具；不写 `NSPasteboard.general`、不改用户设置/TCC。不通过 mock 绕过实际发布、文件路由或生产画布；可注入 helper/校验计数、编码器/写盘故障、选位置与系统指针读数。用确定性的 helper/时钟或进程完成事件验证分支，不以真实机器偶遇的压缩收益或 AppKit 自动补刷作为断言。下表为自动化回归矩阵；独立的实机项目见表后。

| ID | 操作/注入 | 必须观察到 |
| --- | --- | --- |
| C1 | 尺寸判定覆盖非正宽高、`5,999,999 / 6,000,000 / 6,000,001` 和乘法溢出。生产发布用 `2880×1800`、`2400×2500`、`2401×2500`、`1200×6000` 跑双开/各自关闭，分别计 helper 解析、启动及候选验证；扩展[全尺寸连续复制](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L164)。 | 恰等且双开走量化；超过、无效/溢出或任一关闭均不进量化，也不提前求值默认 resolver。大图板上 `.png` 等于本次原字节、零候选校验；成功仍 `+1`。 |
| C2 | 小图双开时重放合格小 PNG、CRC 损坏/不完整、DPI 改动、无收益、质量失败及超时 helper；检查实参、验证次数及迟到清理。沿用[真实 helper](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L11)、[DPI 测试](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L92)、[隔离 helper 测试](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L186)。 | 仍为 speed 11、现有质量档与 500 ms 截止，只有合格且更小才替代原字节。不用 oxipng，不因快路径削弱合格判定；迟到/回收无写板。 |
| C3 | 1×/2×/非整数、亚 1、NaN/无穷，测普通发布、长图文件和兜底倍率。带 ICC/透明图比较原 PNG 与板上图；分别注入编码失败、`NSPasteboardItem.setData` 失败及清板后写失败。参考 [`testEncodingFallbackAndFailedPublicationNeverRetry`](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L123) 和[编码 DPI 回归](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L1497)。 | 宽高、pHYs、点尺寸与颜色/透明语义一致；NaN 和无穷走 2×，有限值小于 1 钳到 1×。编码失败只尝试一次原尺寸 NSImage；item 准备失败不清板，版本增量 0；写失败不重试，至多 +1，两类发布失败均无成功回调。 |
| C4 | 快/慢路径分别连续复制 A/B，另一个写入者再发布 C；重复未预读退出、F3 新/旧复制身份与普通完成/贴图复制。参考[普通动作时序](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L61)、[贴图菜单/快捷键](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L155)、[旧身份匹配](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L413)。 | 成功只改板一个版本，返回立即读到，退出仍能读；C 不被迟到结果覆盖；不写旧标记且 F3 语义不变；遮罩要求退场的先退场，贴图保持可见。 |
| S1 | 从页面长截图的生产保存回调快存 PNG。取 `2880×1800` 和 `1200×6000`；覆盖两个压缩开关的四种组合。另在 S3 的面板用低于门槛的图及确定性 helper 验证「复制量化但文件不优化」与「复制不量化但文件获准优化」。记录应用 PNG 编码次数、板上字节、原子提交时的原文件以及后台调度参数。 | 一次应用原 PNG 编码和一次发布；剪贴板可量化的用合格候选，否则原样。**初次落盘**严格等于私有原 PNG；若板上确实选择了量化候选，初次文件字节与板上不同。文件动作按最终配置、预算单独优化。 |
| S2 | 页面长截图快存/另存 JPEG、支持尺寸的 WebP；WebP 快存单边 `16,383`、`16,384`（用窄图分别测宽/高），显式选择超限 WebP；反向切换面板默认 PNG 与实际 JPEG 或默认 JPEG 与实际 PNG。 | 用 ImageIO 核对文件类型、尺寸及 WebP 逐像素往返。仅快存超尺寸 WebP 改到 `.png` 并用同一次原 PNG，无损保留像素；显式选择超限 WebP 明确报错，不写假后缀文件。 |
| S3 | 强制另存为、设保存前询问、及模拟快存路径不可写三支分别进入选择器。在选择器中人工/注入等待、将命名板改为 C、选最终 PNG 或取消；用真实高熵长图使暂存 PNG 达数十 MiB。参考[保存/取消现有回归](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L116)。 | 面板打开前同步发布完，App 的短作用域已结束，内存只持源 CGImage 和轻量引用、无整份编码 PNG/量化 PNG/旧长截图会话；选择 PNG 仍落与本次原版相同的字节，编码总次数为 1，C 不被改回。取消无保存和成功提示，文件按分支清理。 |
| S4 | 注入暂存创建失败、encoder 已调用但失败、读取暂存失败后分别恢复可读/不可读/截成 0 字节，以及写板或最终文件失败；改选 JPEG/WebP、PNG 或取消。 | 不可供板时只兜底一次，不量化/回读板。只在尚未调用时允许为文件首次编码；曾读失败的源重验非空/可读才复用，不交付 0 字节。JPEG/WebP 独立，写板失败不阻断保存；最终文件失败无成功提示/偏好更新，RAII 清理。 |
| S5 | 长图 A 打开另存为，夹入独立 B 输出和 C 写板，再确认/取消 A。分别在同卷新文件、同卷覆盖和跨卷目标确认 PNG（可注入卷身份）；挂住门外复制验证短门不被占用，另模拟优化拒绝/超时/同名版本变化，以及启动清理已注册无主暂存。 | A 只用自身原字节；新文件权限与普通保存一致，覆盖沿用原权限，不泄漏私有权限策略。跨卷只原子交付目标同卷完整副本；清理不碰 B/C、已提交文件或持久历史。优化不加编码、不改板/成功提示；普通保存不复制。 |
| W1 | 注入 `pointerLocation` 计数，复用 [`CursorSystemProbe.installPointerLocation`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L1494) 探针。给旧事件画布 A 和实际指针画布 B 不同位置；覆盖不同模式、同点、目标从 A 到 B/到 `nil`，投递已取消的旧 tooltip，再重复绘制。 | 一次移动实际指针只读一次，只路由 B；遍历最多 1（无需求/有效快照为 0），绘制不重扫。旧画布瞬态消失、旧 tooltip 不回弹且零窗口扫描；单次至多一次有资格的 `set`，无目标不设。 |
| W2 | 直达选窗以多层候选直接首绘；然后同候选移动、换候选/层或离窗；跑普通吸附、`windowSnap == false` 和直达 OCR/长图，验证放大镜仍随动。有选区时横跨按钮/手柄。 | 首帧有正确 `1/n`。无放大镜且候选/几何/标题/层未变才豁免整罩重绘；有放大镜时按位置/像素更新。高亮、手形和 pill 共用摘要，提示和手柄正确，不强制同步绘制。 |
| W3 | 先让位置 A 有深层悬停，不发移动即按下 B；让 `focusWindow` 同步触发 `onBecomeKey`，当时全局读数仍在 A 或已到 C。含 A/B 前窗相同、C 前窗不同的深层保留用例；两处 `.creatingSelection` 各跑甩鼠、未命中、亚阈值松手，另测后栈变化、选窗 4 pt、按住改深度。 | 两处均按按下坐标及激活前的有效层绑定，已有选区外轻点仍点选窗口。按下点前窗改变则重置、同前窗按其新栈取模，不被激活时的 C 重置；松手不借悬停改目标，空按下/失效绑定不抓，4 pt 仍通过。 |
| W4 | Tab / Shift+Tab 用当时指针；屏 A 仍 key、实际指针在屏 B（两屏像素不同），投递裸 `C`、`Shift+C`、Space、连发和无合资格目标；跨屏前挂住 A 的选窗。另跑同点换源/模式、最大化遮挡、OCR/长图、Option 阴影，参考 [Z 序遮挡](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L1101)。 | 不借 A 的像素、绿勾或深度，只执行 B 的合资格动作；单纯移动/连发不作废，真实跨屏操作照 Batch 1 作废；无合资格目标不回落 A。同一 Tab 不重扫，普通不穿透前窗；OCR/长图资格与 Option 松手语义不变。 |
| W5 | 不发移动做入场/已 key 重聚焦、非 key 双窗、App inactive→active、菜单/模态/保存取消、窗口化边距与内联文本及序号；含同点变更命中区域。保留[重聚焦](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L89)、[inactive](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L157)、[原生编辑器](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L526)及 [`testSaveCancellationRestoresOnlyTheCurrentCanvasAfterDialog`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L1662)。 | 两块 tracking area 保持各自的激活范围；退出不依赖后续移动。不能只比坐标而漏刷新，inactive 更新预览不设光标。对话框、透明区及原生编辑保有所有权，现有优先级回归不变。 |
| W6 | 从各拖拽态跨过另一屏/色板/工具按钮，投递移动、`cursorUpdate`、Space/修饰键；两种点击入口分别测亚阈值、刚到阈值、越阈值拖回；交付已作废选窗回调。参考[跨画布锁](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L468)、[`testLateCallbacksAndIsolatedCaptureCannotWriteIntoAReplacementSession`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L943)及 Batch 1 的任务完成屏障。 | 拖拽仍属起拖画布；`moved` 一旦成立不恢复成点击，松手正确解锁；迟到帧和退场后通知不改像素、光标或其他会话。 |

### 必要实机观测

- **M1：主线程、编码与内存。** 同机同图比较 `2880×1800`、`1200×6000` 和数十 MiB 高熵长图的「复制」「快速保存」「另存为停留后取消/确认」，分别记录原编码、准备/原子写盘、helper、校验和面板期间的应用持有对象/峰值；区分系统剪贴板、文件缓存与应用自己的副本。大图的主线程不再出现 helper/候选校验；同次 PNG 只编码一次，等待时无整份 PNG 内存。额外暂存 I/O 单独记录，不把 500 ms 或历史耗时当整条路径 SLA。
- **M2：真双屏与原生所有权。** 用不同倍率/相对位置的显示器测试密集移动、跨屏甩鼠立刻点击/Tab、跨屏拖拽、窗口化贴图透明边距及原生编辑。对照每个移动的采样/扫描/重绘次数和实际落到的窗口，验证不等系统偶然补刷、不抢原生指针；记录硬件布局、是否用隔离测试环境以及未验证项。自动双窗夹具不能替代这项。

## 撤回尚未松手的选择

新框拖过阈值、尚未移动或拖回起点时右键都只撤回本次尝试。随后旧左拖和松手不补框，不交付识字、翻译或长截图；新的有效松手仍按原规则自动交付。
