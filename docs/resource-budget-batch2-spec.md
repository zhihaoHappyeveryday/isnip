# 截图资源 Batch 2：内存峰值、贴图历史与资源治理规格

**状态：Batch 2 已实施；M1–M3 实机观测留待 Batch 3 合并后统一执行。** 下列基线源码及测试锚点以原规格修订时的 `15f9c64` 为准；实施后优先按符号名定位。**硬前置顺序：[Batch 1](capture-safety-batch1-spec.md) → Batch 2 → [Batch 3](capture-smoothness-batch3-spec.md)。** Batch 1 须先合入并验收；本批的文件提交、helper 回收及启动清理是 Batch 3 的前置。

## 问题与目标

| 问题 | 基线证据 | 本批结果 |
| --- | --- | --- |
| 纯矢量标注也解码原图；拟合预览反复全尺寸跑模糊 | [标注打开即解码](../Sources/AirSnipApp/CaptureOverlayController.swift#L357)、[导出再解码](../Sources/AirSnipCore/AnnotationRenderer.swift#L64)、[绘制内裁剪与模糊](../Sources/AirSnipCore/AnnotationRenderer.swift#L250) | 源图按区域取像素，预览缓存按显示像素和字节限额；导出仍按源图像素严格绘制。 |
| 等待系统取帧时会话和画布仍被强持有，退场后才由 ARC 间接回收 | [长截图循环](../Sources/AirSnipApp/LongshotOverlayController.swift#L507)、[重截跨 await 持有画布](../Sources/AirSnipApp/LongshotOverlayController.swift#L849)、[孤立窗口截图](../Sources/AirSnipApp/CaptureOverlayController.swift#L4416) | 等待只持有一次请求所需对象；终止时先取独立输出，再解除会话自身对大对象的全部引用。 |
| 长截图存多版底栏像素，向上拼接和重访需要复制已确认的整段 | [底栏快照](../Sources/AirSnipCore/LongshotEngine.swift#L1868)、[向上搬移](../Sources/AirSnipCore/LongshotEngine.swift#L1861)、[重访摊平](../Sources/AirSnipCore/LongshotEngine.swift#L1429) | 用分块行存储和共享的底栏版本保留全部原有撤销能力；重访和缩略图不摊平。 |
| 批量关闭先保留整批贴图；同步背压会死锁；写盘失败会丢历史，退出先关窗 | [批量持有窗口](../Sources/AirSnipApp/PinWindowController.swift#L230)、[历史队列等待主线程](../Sources/AirSnipApp/ClosedPinHistory.swift#L319)、[写盘回历史队列](../Sources/AirSnipApp/ClosedPinHistory.swift#L345)、[失败删除条目](../Sources/AirSnipApp/ClosedPinHistory.swift#L371)、[`saveOpenPinsOnQuit`](../Sources/AirSnipApp/PinWindowController.swift#L242) | 平常关闭逐张移交，主线程不等磁盘；失败留可恢复副本。退出先确认历史可恢复，取消退出时原窗口仍在。 |
| 后台文件压缩无总体上限；先覆写量化的中间版本；子进程回收可能阻塞 | [保存启动及两次覆写](../Sources/AirSnipApp/SystemServices.swift#L679)、[无期限等待文件 helper](../Sources/AirSnipCore/ImageCodecs.swift#L418)、[同步 waitpid](../Sources/AirSnipCore/ImageCodecs.swift#L616) | 派发前限流，两阶段共享期限，完整结果最多替换一次。应用线程不承担子进程回收。 |
| 多屏先解码全部屏幕；手动长截图无滚动仍每 100 ms 唤醒 | [屏幕像素大小](../Sources/AirSnipApp/SystemServices.swift#L195)、[立即解码](../Sources/AirSnipApp/SystemServices.swift#L207)、[空闲轮询](../Sources/AirSnipApp/LongshotOverlayController.swift#L938) | 屏幕像素按需读取；手动长截图无有效滚轮事件不取帧、不定时唤醒。 |

### 共同不变量和成本口径

- **保住成果**指：除用户主动取消、已有设置执行明确的历史淘汰或主动清空外，不因资源不足、磁盘失败、异步失效或后台优化而丢弃已接受的截图/贴图或其可撤销历史。拒绝**尚未接受的新贴图**时，调用者继续持有原稿或未消费的剪贴板身份；不把拒绝报成成功。磁盘不可写且仅有内存副本时，不能承诺强杀、断电、系统终止或用户外部删文件后还能恢复；正常退出必须按第 4.4 节处理。
- **像素所有权**指持有图像及其 backing 的实际生存期，不是 Swift 包装对象的个数。内存/预算用 MiB（`1 MiB = 1,048,576 B`）和物理像素计。4 B/px 时 `2880×1800 ≈ 19.8 MiB`，`1200×30000 ≈ 137.3 MiB`，`2880×30000 ≈ 329.6 MiB`；有行对齐、宽位深时更大。用带溢出检查的实际 `stride × height`（预算时至少 `width × height × 4`），计入在途和失败重试；共享的同一底层对象不当作新副本。不能把估算当成进程 RSS、helper RSS 或 GPU 驻留值。
- **主线程负责交互、会话及接纳；后台负责可能挂起的历史及优化 I/O、相应编解码与进程回收。** 除既有复制/原文件交付和明确的最终图生成之外，不把大图工作塞进主线程或拖拽回调。主线程不等历史队列；历史队列不等主线程。所有可能晚到的完成、失败及清理都按所属身份和代号处理，不以 `Task.cancel()` 代替核验。
- **沿用 Batch 1 的正确性守卫。** 应绘制标注失败不交付原图、不退场；普通保存取消/失败保留同一草稿。过期选窗无副作用，同屏裸 `C` 不作废在途选窗，成功/失败接纳都清绿勾；实际切屏及退场照旧作废。长截图已有确认实帧失权后仅操作现有成果，成图失败不退回首屏，显式撤销作废待确认步。长截图保存依旧先结束会话、同步复制一次，再进入保存；保存取消不撤销复制、不弹「已复制」。

## 1. 标注源、模糊预览与遮罩像素

### 1.1 只解码实际使用的像素

- 截图快照、固定贴图（窗口化和全屏标注）、独立图编辑、异步孤立窗口编辑使用同一只读像素源约定：持有原始 `CGImage`、物理尺寸、投影和源代号；提供指定区域的 RGBA 访问，不能在构造、首绘或文字/矢量操作时生成源图的整幅 `PixelBufferRGBA`。矩形、箭头、手绘、文字、编号、高亮和光效不要求读取原始 RGBA。最后真的导出可以分配一张全分辨率目标位图，直接绘制原 `CGImage` 和标注；目标位图不等于另有一份全分辨率源图 RGBA。零标注沿用直出/独立裁片语义。
- 去掉独立编辑启动时为显示合成的「屏幕大小 CGImage + 该图完整 RGBA + 原长图 RGBA」组合：普通画布直接绘制背景、拟合区域内绘制原图/显示派生图，保留原图投影和最终输出尺寸。孤立窗口安装结果和自截图也不预先生成整图 RGBA。局部光栅以独立缓冲存活，长期缓存不要把 `CGImage.cropping(to:)` 的整图 provider 作为诸多裁片的隐式父对象。
- 多显示器仍冻结所需屏幕 `CGImage`、窗口候选、原有坐标及每屏倍率，但移除 `CapturedScreenSnapshot.rawBuffer`。放大镜/拾色才读对应小区域：沿用物理像素取整及边缘钳位，11×11 放大镜一次读窗口而非逐格解码；键盘拾色必须取当前画布的真实像素。拾色缓存全会话合计不超过 `256 KiB`（如至多四个 128×128 RGBA 块），不缓存每个鼠标点和未使用屏幕。长截图起始只解码选区原始裁片，沿用自身现有取整；OCR 仍用原始像素。
- **取样失败不当作写板失败。** 放大镜用中性网格/「—」占位，不沿用旧像素或假颜色，保留位置和选窗/框选能力；裸 `C` / `Shift+C` 读不到像素时不清或写剪贴板、不闪绿勾、不发「已复制」，清此画布已有的确认反馈。非选窗态裸 `C` 留在编辑中可重试（同屏在途请求仍有效）；`Shift+C` / 选窗态 `C` 仍按 Batch 1 立即终止并作废。取样成功但尝试写板失败也按 Batch 1 立即终止。不可为取样失败临时全屏解码。
- 切换底图/自截图，用源代号作废局部像素与派生背景；包含 [`blurredBackdropCGImage`](../Sources/AirSnipApp/CaptureOverlayController.swift#L834)，不能在 `triggerRecaptureSelfUI` 后继续用旧源的惰性缓存。
- 窗口、遮罩和渲染层继续按窗口/屏幕可见区域定尺寸，滚览按原图投影裁出可见部分；不创建与 30,000 px 原图等高的 AppKit backing、全图中间 layer 或常驻屏幕副本。[可见区绘制](../Sources/AirSnipApp/PinWindowController.swift#L314) 和 [遮罩绘制](../Sources/AirSnipApp/CaptureOverlayController.swift#L1312) 同时验收。Core Graphics/ImageIO/WindowServer 内部解码及缓存是否出现大峰值须实机检查，不能由只读源码断言为零。

### 1.2 同一模糊定义，两个输出分辨率

1. **共享有效区域。** 保留 Batch 1 的模糊最小 `2×2 pt` 规则和源图物理像素交集判定：坐标以完整源图投影左上为原点（滚览时不是 viewport 左上），两轴用各自的源像素数/投影长度；最小边向下、最大边向上取整，再夹到实际成图半开边界。普通截图让 [`cropRawSelectionImage`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4485) 与 [`bakeCurrentSelectionOutput`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4513) 共用实际裁切的整数像素矩形：原图裁切的起点是 `floor(sel.minX/Y × backingScale)` 再按图边界夹取；标注和预览用该实际像素原点的逆投影，而不是未取整的 `sel.minX/Y`，避免相差 1 px。显示倍率只用于目标显示采样，不替代源图映射或改 DPI。取样用未合成底图，效果限于同一圆角及成图边界，维持原 Z 顺序；部分出界的裁片按自己的源映射画回，不拉伸。viewport/dirty rect 只裁显示，不改变判定、圆角或实际采样边界。
2. **共享物理半径和滤波。** 延续 `r = min(96, max(2, round(blurRadiusPoints × max(1, sourceScaleX × 0.65))))`，单位是源图 px；参见[半径换算](../Sources/AirSnipCore/AnnotationRenderer.swift#L261)与 [96 px 上限和三轮 box blur](../Sources/AirSnipCore/ImageCodecs.swift#L198)。显示上的有效半径由这个同一物理半径投影至各轴；拟合之后不足 1 个显示像素时绝不把它上调到 1。预览不得另用更强滤波、放宽圆角/遮盖范围，或从 viewport 外推错误的采样边界。
3. **导出精确，预览按比例分层。** 严格导出始终按源图全分辨率精确分块计算，三轮 box blur 每轴带足 `3r` 取样光晕，只在真实有效裁片边缘钳位（不在块/viewport 边缘钳位），不使用预览结果。1:1/近 1:1（按源对显示物理像素计）的预览也对可见区域做带光晕的局部精确模糊，再投到同一显示网格，比对严格输出重投影。高缩比拟合允许在显示网格近似取样，仍须同一圆角及有效覆盖范围、不越界、不额外扩糊；对照严格输出重投影验收平滑色块/渐变等低频误差和合理视觉一致性，不以任意高频纹理逐像素相等判失败。两层预览都保持透明度、原色彩语义及第 2 项的半径投影，不能用更强滤波遮掩误差。
4. **缓存按结果，不按鼠标点。** 整个活跃截图会话的模糊预览缓存（含当前拖动可用的暂存结果）用实际像素字节计，上限 `16 MiB`，满了回收最少使用的栅格块。键是源代号、源有效区/物理半径、显示像素网格（包含两轴比例、相位和块位置）及影响栅格的处理规则，同一结果跨重绘、对象或撤销可复用；圆角若只在最终裁剪则不重复生成栅格。切换底图或屏幕/倍率改变时不命中旧映射。预览与严格导出每个渲染操作的额外局部工作缓冲上限 `32 MiB`（不含唯一原图、已登记的缓存、最终输出和可选阴影输出）；大区域拆块，不建立另一整幅浮点/RGBA 工作图。
5. **拖动只合并最新需求。** 每会话最多一个在算的预览和一份可覆盖的最新参数；在途任务与待显示结果按源/几何代号验收，不逐事件建缓存或积累持有整张图的闭包。每次开始新工作块或交付前查取消/版本；任务从当前原生像素调用返回后不再持有旧源。未得到当前精确匹配的结果时只显示当前编辑轮廓，不显示旧轮廓下的模糊或更强的替代效果。完整导出不等预览、不用预览栅格充数；局部源像素、工作块或应绘制结果不可用就按 Batch 1 保留草稿并报错，不交付未打码图。窗口阴影失败仍只可回退到已经正确合成的图，OCR/转长截图的原像素旁路不改变。

## 2. 异步抓帧与退场：独立输出先成图，资源先清空

### 2.1 挂起时不强持有会话

- 核对首帧、自动/手动抓帧、暂停确认、回退/重连、从头重截和孤立窗口截图。悬挂前在主线程拿一份轻量参数（显示/窗口 ID、矩形和比例、排除 ID、选区像素宽高、滚动/定位参数、会话/任务代号），再将等候放进不持有控制器的请求。`LongshotCaptureSource` 初始化不接收整份初始裁片去读取宽高；不把 `LongshotCanvas` 传给 `readRestartFrame` 或其匹配闭包，不把画布、面板、宿主 view、初始裁片、旧帧带过睡眠/系统 await。只允许一次调用确实需要的系统 filter/config/AX 句柄随调用活到返回；它们与持有图像或面板的会话对象分离，也不为每帧无故重枚举所有屏幕/窗口。若单次取帧需前后读位置，允许暂持该次系统返回的唯一原生帧，核验后才生成待提交像素；不从会话借用旧像素。
- 恢复后用弱引用仅在**不挂起的主线程提交段**中获取会话，核验当前会话/目标、画布版本及任务代号，再比对帧、更新画布或发下一步。不能在异步闭包开头 `guard let self` 然后调用持有 `self` 的异步实例方法。对已失效请求，成功帧原地丢弃，失败不提示，结束清理不清新任务句柄或选窗忙状态。新一轮 await 前释放不再需要的帧像素；不保留多份待确认帧。首张实帧确认后立即可释放仅作占位的初始裁片，后续重建帧源用保留的宽高，不能把等替换帧误判为回到首帧前。系统可能直到返回才释放该调用自有的资源，但它不能借此留住编辑会话；不得等系统取消成功才退场。

### 2.2 终止次序（适用于复制、保存、进入标注、OCR、取消和清理）

下表描述**不可逆退场**。普通截图保存先按 Batch 1 §3.2 作废在途请求、清绿勾并可逆隐藏，实际保存成功且通过二次校验后才进入资源释放；取消或失败不清草稿。页面长截图成图成功后先完成本表，再在回调中复制和保存；贴图接纳前不退场（§4.2）。

| 阶段 | 强制顺序和可观察行为 |
| --- | --- |
| 1. 作废 | 主线程独占本次成图/终止尝试，推进版本、撤掉请求和待确认步的接纳资格，再尽力取消任务。任何准备中的回调或事件均不得插入新帧，不能借退场重复提交。 |
| 2. 取得独立结果 | 输出动作按 Batch 1 资格从已确认画布/已合成源准备像素和轻量交付参数。小区域的裁片不借用整屏 provider，长图输出直接拥有自己的目标像素（见第 3 节），允许转移恰好属于输出的所有权。取消/直接清理不成图。成图失败不进入不可逆阶段，不清确认画布或显示预览；仍保留现有重试/权限状态。 |
| 3. 解除所有会话所有权 | 标记不再可操作，调用 `clearColorCopyConfirmation()` 清绿勾与定时器，清任务句柄、`pendingScroll`/定时唤醒和所有 session-owned 画布、缩略图、初始裁片、帧源/等待参数、遮罩源和前景、像素缓存、内联编辑器及会话模式中的大对象引用；晚到任务不能重新装回。注销所属 monitor/临时 Carbon 热键、观察者，取消面板/图像相关任务，关窗并拆下 content/hosting view，解除事件闭包。保存中的临时隐藏不是终止，不提前清草稿。 |
| 4. 交付 | 清理已同步完成、状态已终止后，外部回调可重入而无第二份输出；回调只能收到独立结果和必要元数据，不持有旧会话的画布/窗口集合。显式取消仍通知一次，直接清理不通知。下一会话不承担旧请求或旧临时热键的清理。 |

`LongshotLifecycleTests` 的[现有缩略图同一性断言](../Tests/AirSnipAppTests/LongshotLifecycleTests.swift#L211)改为「进入回调时已为空；晚到结果后仍为空」，并验证画布、帧源、初始裁片和面板引用已解除。保留原有像素、单次回调、重入、迟到帧/错误和所属热键断言；已终止控制器的末次像素高等**数值**可继续供现有诊断/测试使用。验证释放时测试自己不要强持有旧缩略图、画布或原图。

## 3. 长截图拼接分块和撤销共享

- 用两端可扩展的**独立行块队列**表示已确认内容，固定头/尾与可撤销的可见补尾仍按既有逻辑组合。每块拥有所存行，不能用引用整个采集帧的长寿命切片代替；prepend/append 只插入新行块或写未满边缘块。移除任一端只回收相应行/块；逻辑行索引及分块查找不把旧像素搬移。基于累计新/修改行数计算拷贝量，等量新增的 n 步总体像素搬运为线性，不是随已捕获高度逐步增长。允许重建少量索引元数据，不允许重建全图像素。
- 底栏撤销版本以不可变行/子块共享，准确比较经现有侧栏清理后的字节；相同行/块复用同一存储，各版本只分配变化的行/子块和引用元数据。不能每段新建一份整栏，仅归因于数组 COW；不同版本可全相同或全部像素都变，后者所需差量允许增长，不任意截断撤销步数。现有规则：先撤可见补尾，再撤最近一个拼接段；向上撤销只移除新增头部行，向下撤销移除新增尾部行并恢复当时之前的底栏；**已经刷新且仍在画布内的重叠行不回滚**，它不是撤销快照的一部分。重访/静止不是新撤销段，保留已有偏移、确认位置、固定栏、侧栏、限高与分段计数语义；`seed` 释放旧块和底栏版本。Batch 1 作废 `pendingScroll` 仍由会话负责，不挪进存储模块。
- [重访匹配](../Sources/AirSnipCore/LongshotEngine.swift#L1429)的行签名直接消费以逻辑顺序提供的行/块；最终精确匹配直接比较所需行的列区间，补尾仍按原规则排除于匹配区。不得用 `top + bottom`、`exportBuffer()`、从块拼出完整区间等方式偷摊平。保留签名、精确匹配优先、歧义/位置核实判定；允许小型签名或索引，不要求本批改变匹配算法。
- 缩略图从逻辑行采样，首帧和补尾也遵守 `160×420` 上限，不先创建不受限的图（[首帧原路径](../Sources/AirSnipCore/LongshotEngine.swift#L2042)）。只有要求图像输出时允许一次完整物化：生产结束路径写入单个独立输出 backing，逐行完成像素转换再把该 backing 交给 `CGImage`，不先摊平全图数组又做一次全图 `Data` 拷贝；测试/诊断的 `exportBuffer()` 可保留显式连续缓冲接口，不进入预览/重访/生产成图链。在交付前，画布仍须保留到成图成功；不是用提早清空达到较低内存数字。

## 4. 已关闭贴图历史：关闭不等盘，贴图先接纳再退场

### 4.1 线程、顺序与单张所有权

**关闭单张、`closeAll()`、退出及 AppKit 关窗回调都不得同步等盘。主线程不得同步问历史队列，历史队列也不得同步等主线程。** 如果主线程等写盘释放水位，F3 正停在 `askMain().wait()` 时历史队列收不到写盘完成，形成「主线程 → 写盘完成 → 历史队列 → 主线程」的环；只把写 PNG 放进另一条队列不解决问题。

- 主线程接受关闭时先标记该贴图关闭、记录关闭时间/顺序号、当前适用目录和显示元数据，然后从**一张**窗口取走该图资产租约（未入盘则连同其唯一未编码载荷）并入异步历史登记，关闭窗口、拆内容并解除该窗口的位图和临时任务；主线程立即回到事件循环，不碰文件或触发编码。无需等待上一张释放才关闭下一张，也不能用另一批会泄漏控制器/原图的闭包代替。`closeAll()` 保留先结束相关贴图编辑的既有顺序，顺序号按当次窗口的原有顺序分配，只遍历/取走单张；不得构造整批控制器或图像快照。重入时同一贴图只登记一次。
- 历史队列管元数据、顺序、恢复租约和状态，后台串行处理每次一张的写出/暂存重任务。未到调度的输入只由登记项拥有，不另排一堆闭包捕获位图。即使前一张 I/O 挂起，后续关闭可以登记、主线程能响应；F3 对已登记的内存待写项不需要等 PNG 编完。恢复文件读取/解码和主线程接纳走异步请求/应答，不能锁住写盘完成、设置、退出或下一事件所需的队列；一个历史恢复最多一个重像素载荷在接纳，拒绝、撤销或过期均归还租约。
- 关闭登记和 F3 按接纳顺序编号，F3 按请求顺序处理，历史读最近关闭且在该请求之前已登记的未消费项，写盘完成先后不改变顺序。设置事务按既有顺序先应用再处理其后的关闭/F3；等待设置时，关闭载荷依旧只入同一预算的单张登记，不由悬挂的设置闭包再拥有。文件/卷身份不符时跳过并保留，不能把路径相同的另一块盘当旧备份。重试/回调按记录和资产代号核验，不复活已消费或已淘汰记录。
- F3 仍先处理触发时识别出的新复制内容；同一个重载荷只做一次有预算的准备，不为每次热键排队一份已解码图。后续剪贴板变更不能把新内容冒充成旧请求。若新复制或历史项在实际打开时被窗口/资源上限、Batch 1 的 `canAcceptRestore()` 或退出拒绝，完成这次请求但不消耗 copy ID 或历史项；新复制被拒时也不替用户打开一张旧图。同一个已成功贴出的复制按既有规则转入历史，旧改写标记仍可读。恢复成功仅在主线程接纳新窗口后逻辑消费；在应答期间租住该条，不提供给其他恢复。清单提交失败保留恢复租约和可恢复材料，等待重试，不暴露第二条逻辑记录；若窗口已再次关闭，以新关闭代号/版本记录，旧消费或写入完成不能覆盖。后台只改清单和文件归属，不再次显示窗口。

### 4.2 预算、接纳与结果不丢失

1. **`256 MiB` 软水位仅约束历史内存载荷**：待写盘、失败重试和正在编码而仍持有的贴图历史像素，同资产只计一次，不提前归还在途字节。普通可见贴图即使无备份也不预留「未来关闭」字节，不计入此水位；可见图及 AppKit backing 的实际内存另记。已有有效磁盘备份、不再驻留历史像素的条目只计元数据。`pinHistoryLimit == 0` 不生成历史关闭记录、不计历史写盘水位；开启后按之后的实际历史移交记账。
2. 可见贴图由 `pinMaxCount` 与单张超大图保护约束（合法的无可复用备份超额图允许至多一张在准备/显示，不因大于 `256 MiB` 永久拒绝）。历史积压达到软水位时优先写出/重试已登记载荷，不再为历史额外预读、复制或积压并行编码；不拿可见图字节或预计的关闭负担挡正常开窗。主线程按实际移交记账，后台释放历史载荷后异步归还。已有贴图仍可立即关闭：移交历史时可暂时越过软水位，不等盘、不缩图、不按字节强行淘汰。
3. **先查接纳再退场。** 截图贴图动作可先用预计尺寸检查，严格成图后以实测尺寸、当前会话资格、窗槽和资产再次确认。在同一次主线程交接中承诺接纳或拒绝，不为超大图预先异步写盘，也不引入额外编辑状态。不能用 [`finishWithPin`](../Sources/AirSnipApp/CaptureOverlayController.swift#L542) 先关遮罩再忽略 `createPin` 的返回值。拒绝提示一次、保留同一草稿/选区/历史；成功先预留可靠窗槽和资产、再退场、再展示，此后不再因背压拒绝。F3/其他新贴图入口共用守卫；F3 保留第 4.1 节的顺序、租约和未接纳不消费。能读尺寸元数据则先判定，未知尺寸最多准备一张，再按实际尺寸决定。
4. **更新已打开贴图不占新窗口槽。** 改像素换资产版本，旧备份不再代表新图；仅移动、缩放、穿透不换版本。已应用修改不因历史水位回滚，可见稿仍不计历史水位，关闭并移交历史才计。普通文件保存应用贴图修改仍按 Batch 1 的二次校验，不用旧 `historyID` 冒充当前资产版本。

### 4.3 可复用备份、保留上限与故障重试

- 关闭记录（顺序、时间、显示状态、目标目录）与像素资产分离。F3 若能在**同卷**安全移动或 APFS clone 出可复用的应用自有备份，接纳后把备份租约移交给打开的贴图；接纳和清单变更前不丢最后一份有效像素，不把仍可被外部覆写的路径当备份。**跨卷直接加载到独立内存，不为 F3 搬入私有资产库**；接纳后屏上图不依赖已消费的原路径。同卷无可安全复用方式也走常规内存恢复。恢复接纳才消费旧记录；恢复失败或被拒不消费。保留宽色域、透明度、原文、显示状态及浏览语义，不预先生成整图 RGBA。
- 未修改像素/原文的贴图重关时，用新关闭时间、顺序、显示状态和当时配置的目录登记。同卷已有合适备份优先移动/clone（路径合适仅更新元数据），不再编码；跨卷或者没有合适备份用常规历史写入，不搬运旧 PNG/TXT。常规写盘失败仍按下述私有区/内存保底与重试。维持 [ADR 0002](adr/0002-keep-closed-pins-by-date.md) 的本地 `YYYY-MM-DD`、命名和跨目录读取兼容。新副本与持久清单成功才退休旧文件；只有无引用、无在途租约且非持久记录所需的应用自有文件才能清理。
- 正常关闭入队即计入用户**当前已应用**的历史条数（默认 20，上限 50），包含待写、失败、暂存和离线状态；超限按逻辑关闭顺序淘汰最早，设 0 清空。退出准备例外，按 §4.4 提交后才应用。配置未能持久化/修剪时不能谎报新上限已应用；保持之前有效配置，按已有错误方式告知。不得因老记录尚未落盘、写失败或正在恢复就绕过条数限制；不允许只按字节淘汰应保留项。被消费/淘汰后才完成的写入只清自身文件，不把记录补回。窗口关闭不留临时监听来等 I/O。
- 目录不可用、编码失败或清单提交失败：保留同一记录的必要元数据与至少一份可重试材料。优先将完整副本和重试记录一起持久化在应用私有区；若连这里也失败，就保留内存载荷供 F3 直接恢复和重试，仍计历史水位。不能因目标路径失败先清本地副本；落盘但无可发现的清单也不算已持久。目标重新挂载、启动、明确恢复或正常退出可触发一次重试，不空闲轮询；用同一关闭代号、日期和目标重试，或直接恢复现有副本。换目录只影响之后关闭，已有项的目标不静默跳到新目录。警告说明「暂未写入历史目录、已保留可恢复副本」，批量失败避免提示风暴；不报「无法恢复」或成功，不改提示样式。
- 启动读取旧清单及已登记的私有重试资产，合并时不重计、不还原已淘汰项；挂起事务可重放，不清除引用中的备份。原路径只暂时不可读时不破坏条目；外部损坏所有副本无法保证可恢复，但不能当作一次成功写盘。意外进程退出只保证已经可发现、持久化的记录，不为纯内存记录伪造承诺。

### 4.4 正常退出和有意改变的基线断言

1. 退出沿用异步 `terminateLater`。在入口停止新接纳，**立即**按 §6 取消所有文件和剪贴板 helper（不等历史），终止活跃截图/长图会话并作废抓屏尝试，再开始保存贴图；尚未显示的 F3 结果被拒且原记录不消费。
2. 退出保存不是 `closeAll()`。保留原在屏窗口、完整像素和资产版本，后台逐张准备退出时应保留的历史副本。按逻辑关闭顺序和当前历史上限计算拟提交清单，**确认应保留的内容已可跨启动恢复之前，不销毁、不隐藏、不超限淘汰原在屏贴图，也不提前淘汰旧历史**。仅在正常目录或私有区的副本和可发现清单均安全提交后，才应用保留上限并真正关窗；历史设为 0 仍遵循用户不保留历史的设置。退出提交不经普通再关闭登记，避免双份记录。
3. 两处写盘都失败或清单不可持久、任何应保留成果仍只能从当前进程恢复时，`reply(false)` 并复位退出状态。原来打开的贴图保持完整可见，未完成的退出写入不变成一份重复的 F3 记录；此前已经关闭的失败项仍可恢复或重试。取消 1 s 进度计时器，并用自己的 `ToastHUD.Presentation` 关闭已经弹出的 `.infinity`「正在保存贴图历史」Toast，再告知本次退出被取消的原因。成功同样撤掉进度；一个尝试只回复一次，不引入强制丢弃按钮。**只有保全成果失败能因本流程否决退出，可选 helper 不能。**

这是有意替换 [ADR 0001](adr/0001-store-closed-pins-on-disk.md) 的「写失败删除记录」，并允许复用 [ADR 0002](adr/0002-keep-closed-pins-by-date.md) 日期目录的同卷备份，不改变 F3、日期目录和可恢复数的用户契约。旧烟测 [`runFailedPinHistoryWriteCheck`](../Sources/AirSnipApp/SmokeTestRunner.swift#L1877) 改为先还原失败的新记录、再还原上限内其余记录；[无效目录夹具](../Sources/AirSnipApp/SmokeTestRunner.swift#L1592) 不再假定该图不存在。仍清理已消费且无引用的公开历史文件，不误删同名外部文件。

## 5. 后台 PNG 文件优化：原版先保存，最多一次提交

### 5.1 准入与 15 秒任务预算

1. 普通快存、另存为、贴图保存和页面长截图保存共用文件保存模块。先按选定格式/DPI 生成并原子落盘可读原版；成功的定义仍是**原版已写成**。仅实际保存为 PNG 且启用文件智能压缩才尝试优化。JPEG/WebP 不进优化；既有超尺寸改用 PNG 的判断、对话框、偏好和 Batch 1 的恢复规则不变。后台启动失败不把一次成功保存改报为失败，不再弹保存面板。
2. 原版落盘后、**派发前**一次性借出槽与估算字节，不排候补。任务重量 `W = 2 × U + 3 × P`，`U` 为按共同口径估算的原尺寸位图字节，`P` 为原 PNG 字节；算术溢出、尺寸或文件身份不可信一律跳过。**常规准入：** 无超额任务、活跃少于 2 且 `activeBytes + W ≤ 256 MiB`。**唯一例外：** 活跃数为 0 时，`W > 256 MiB` 的合法单图可占 1 槽**独占**运行，完成回收前不接受任何其他文件优化。大长图或 XDR 全屏不因估算字节被永久拒绝，也不套用 Batch 3 剪贴板的 6M 门槛。估算不等于 helper RSS；超时后尚未停止/回收仍算活跃并占预算。
3. 票据只携带目标路径、文件身份、版本、尺寸/DPI、字节数、参数和时间，不捕获 `CGImage`、原 PNG `Data`、面板或会话。从身份一致的已落盘原版分块复制或安全克隆至工作区；helper 不直接读用户路径作后续阶段输入，不写目标或原地优化。工作区在目标同卷的随机私有目录（`0700`），输入、`quant.png` 和 `oxi.png` 分离，并注册 §6 启动清理。目标不可安全暂存则跳过；不把三份图以 `Data` 并驻内存，不做跨卷非原子覆写。
4. **使用同一个单调时钟的 15 秒截止时间，自拿到两种票据时起算。** 包含派发延迟、输入准备、两个 helper、校验和提交前等待，不给每阶段各 15 秒。启动任一阶段、读取/校验候选、进入最终提交前都检查剩余时间，后台长循环可按块中止。超时/取消从此禁止提交，终止进程由第 6 节监督；对已经在限期内交给内核的原子提交，不声称能撤销系统调用。可选优化不等待到期才允许应用保存或交付复制。

### 5.2 两阶段和短文件提交门

- 保留 `pngquant --speed 1` 和现有质量档，阶段 1 只写私有候选。阶段 2 `oxipng -o max --strip safe` 只在阶段 1 有效且严格小于原版时用该候选；若 `pngquant` 缺失、拒绝质量（exit 99）、输出 ≥ 原版或其他不可用结果，只要仍有效且未超期，**仍用私有原版跑 oxipng**，保留无损降级。只有阶段 2 产出严格小于原版的有效文件才提交；否则保留原版，即使量化中间件有效也不交付。取消或超出 15 s 不再启动下一阶段、不提交。
- 仅用通过文件长度上界、完整 PNG 块及栅格校验、尺寸和有效 DPI 与原版一致性校验的普通文件；不以文件头或 exit code 代替完整验证，不从 FIFO/符号链接读候选。校验按块/行工作并且服从同一任务期限，不解出第二份完整 RGBA；保持原文件质量档允许的量化语义，不要求量化后逐像素无损。中间产物非收益或异常大不载入内存；超过原版长度上界的候选不接纳。读写失败不尝试「恢复」去覆写可能已经被用户改过的目标。
- **原版入口预留 `PNGSource`：** 接受从 `CGImage` 按原编码规则生成的原 PNG，或已编码完成的可信私有文件 URL（与该次像素尺寸、DPI 对应）。两种都先准备好最终目标同卷的完整文件，再进同一短提交门；编码、验证、跨卷分块复制均在门外。预编码输入不重编码、不从剪贴板读，失败不消费仍需用于快存转另存为的源；Batch 3 负责其操作级暂存生命周期。原版一旦落盘，后台优化只持目标/票据，不持 `PNGSource`。
- **提交门只管短交付。** 对同一规范化目标（规范父目录加文件名，路径别名归一）串行交付原版和优化候选。在提交门这一步，主线程只推进内存版本号，不等后台锁或同步文件协调；每次原版提交都领新版本，包括不开优化/未抢到预算的保存。后台完成原版提交才算保存成功，普通保存仍按 Batch 1 身份接纳结果；未进入原子提交的失效尝试不写出。后台优化在门内、最后一次替换前检查截止时间及 `(版本号, dev, ino, size, mtime)` 是否与该版原文件匹配，并确认规范父目录及目标身份仍有效。目标不存在、被替换、可检测的外部改动或版本已推进则不提交。校验/复制大文件、helper、会话反馈与模态都不进门。
- 已存在目标优先通过 `FileManager.replaceItemAt` 同卷原子替换；在能确认目标未改动、候选仍完整的情况下可降级为同卷原子 `rename`（先使候选具有原目标权限）；新目标也原子移交。保留权限，不做全量文件元数据强校验。B 原版落盘后，A 不能盖回去；A 已进入原子调用时也不靠回滚恢复顺序，由同目标串行交付让后提交的 B 落在后面。对任意外部写入不承诺「检查加重命名」是文件系统上的一个原子比较操作；已测到目标变化或无法确认安全时只清本任务资源，不重建目标。
- 优化至多产生一次内部结案（已替换 / 保留原版及原因），用于测试/诊断，只交付元数据，不兜住结果 `Data`；不新增用户成功提示。非 PNG、开关关闭、用户取消保存不启动 helper。原版写出后的跳过、失败和超时不触发再次编码或更改剪贴板。

## 6. helper 的退出、回收和临时资源

- 文件优化与剪贴板可共用进程监督，但不共用参数、发布或时间策略。用私有进程组和默认不继承 FD 的启动，stdio 指向 `/dev/null`（没有要等待排空的 pipe）；每个成功启动的 PID 只有一个后台监督者负责退出状态与最终回收。通过进程退出通知和/或 `waitpid(WNOHANG)` 探测，正确处理 `EINTR`、已退出与启动失败；不在主线程、历史状态队列或一般 Swift 合作线程调用无期限 `waitpid(..., 0)`、`waitUntilExit()` 或阻塞任务 join。进程通知不是已经退出回收的证明；正常成功依赖按时取得正确退出状态。
- 到截止时间，调用方先确定回退，不等回收；后台给私有进程组 `SIGTERM`，宽限 `30 ms` 后对仍须清理的组发 `SIGKILL`。即使组长因 TERM 先退，也先处理整个私有组再回收组长，避免遗漏忽略 TERM 的后代或给已复用 PID 发信号。应用仍运行时，监督者负责确认回收、关闭 FD/注销通知及超时源、清工作目录和释放票据；成功时在调用方验收后清目录。停止响应的系统 I/O 不保证立即收尾，限制未回收的任务数，不忙轮询、不提前腾槽。
- **退出取消从入口立刻开始。** 一开始就禁止文件和剪贴板 helper 的新启动/结果接纳，向全部活跃私有进程组发 `SIGTERM` → `30 ms` → `SIGKILL`，与历史提交并行；不等历史成功才发。可选 helper 从退出入口起异步短等**最多 500 ms**（含宽限），预算内尽力清工作目录。未收尾也**绝不因可选 helper 否决或继续拖延退出**；发出 `SIGKILL` 后，应用退出留下的孤儿由 `launchd` 接管回收，未清目录留给启动清理。若历史导致 `reply(false)`，已取消的任务不恢复、不提交，原监督者继续清理，实际回收后才归还票据。
- **启动孤儿清理器。** 剪贴板、文件优化及 [Batch 3 长截图暂存](capture-smoothness-batch3-spec.md) 使用同一注册机制：登记各自私有目录前缀、可定位的受控根/目录及归属，含目标卷上的私有准备目录。启动仅清理可确认是应用创建、无活跃拥有者的注册临时目录；不可访问的卷不误判，不扫描/删除任意同名用户目录。历史持久备份/失败重试材料不注册为临时目录，不由此清除。正常释放仍由各操作负责，不加轮询。
- **剪贴板仍按 [ADR 0004](adr/0004-publish-clipboard-images-once.md)：** 遮罩先退场，同步选择 `pngquant --speed 11` 的合格 PNG 或已有原 PNG，最后只发布一次。仅把[主线程同步回收](../Sources/AirSnipCore/ImageCodecs.swift#L616)移到后台，保留从尝试启动 helper 起的 500 ms 截止时间：同步等待按时且可用的结果，到期即结束等待，不把 30 ms 回收宽限、晚到状态或文件管道放进主线程等待；原有编码、磁盘准备和候选验证不计入这个 helper 等待承诺。到期返回原 PNG，监督模块可继续清理但不带剪贴板引用。剪贴板通道最多 1 个尚未回收的 helper；若上次超时仍占用，当前复制直接按现有不可用回退机制发布原 PNG，不排任务或回写。批次内不改成功候选的验证、质量/DPI、复制版本或警告规则。
- [`ClipboardPublicationTests.testIsolatedHelperMatrixAndUnreadPublicationSurvivesExit` 的连续超时循环](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L327)先断言板上结果同步可读、无迟到写，再等待该轮后台回收及目录清理完成后开始下一轮；单槽下不能拿上一轮仍在回收时的回退冒充下一分支已执行。另测刻意占槽时立即回退。文件压缩共用监督约束，不套用剪贴板的 500 ms helper 等待预算（文件总期限 15 s，退出短等是另一个预算）。

## 7. 手动长截图空闲休眠

- 启动仍完成一次首帧准备和原有有限重试；无滚动且无自动步/显式重试时不存活一个定时醒来的手动任务。保留已有全局滚轮监听和真实滚轮/触控板及惯性筛选，仍过滤合成滚轮标签，不吞用户滚轮，不新增全局键/滚轮监听。只传递事件信息与代号至主线程，不给每个高频事件起抓帧任务。
- 有效滚轮到达，设手动采样截止为「最后事件的单调时钟 + 850 ms」。当前无采样时启动单一合并任务，首轮让画面约 `100 ms` 稳定（测试时钟以 `100 ms` 为准），活动窗口内最多每 `100 ms` 取帧一次，无积压、不补发错过的采样，最晚到截止即不启动新抓帧；有效后续事件延长同一个截止。首帧尚在取时只记截止，仍按首帧语义接纳，不能并发起第二路。空闲后新事件可再唤醒；清任务槽与检查是否有新唤醒必须在主线程同一状态机内，迟到的停止动作不能清下一任务。
- 手动介入自动模式仍按原规则结束自动步并转手动；Space 暂停可确认已经发出的自动步，显式撤销立即作废该步、等明确继续再核实位置。用户正常手动滚动仍可工作；达到限高、Batch 1 的仅导出态、等待明确继续或已终止时不可因滚轮重启。恢复到可采集状态只按现有明确继续/会话后续规则，不以计时器续截。到达页面底部仍允许用户向上滚动回到已捕获内容；「到页底」不等于「达限高」。
- 移除手动轮询后，辅助功能权限不依赖 `NSApplication.didBecomeActiveNotification`（`.accessory` + `.nonactivatingPanel` 下长图控制栏不可靠触发它）。只有 `needsAccessibilityAuth == true` 且用户已点 [`openAccessibilityAuthorization`](../Sources/AirSnipApp/LongshotOverlayController.swift#L273) 时，临时监听 `NSWorkspace.didActivateApplicationNotification`；从系统设置切到任意应用时复检一次，无需 iSnip 变为 active。完成这次复检、获权、Batch 1 失权态清标记或退场即注销；用户明确继续等本来需要权限的动作仍可按需检测。保留零段且仍有自动意图时的获权恢复，只标记 `needsSourceRebuild`，不清 `hasConfirmedFrame`。普通暂停、撤销等待、限高、仅导出或退场不能因获权续截；正常手动静置 0 额外唤醒，无权限轮询。

## 本批不做与实施顺序

- **Batch 1 已合入并验收是硬前置。** 保留草稿和保存状态，接上会话/操作代号再切换像素源和异步结构；长截图先接分块输出和生命周期，再切手动循环。历史先拆跨队列同步等待再记账；文件优化先接监督/提交再开多任务。不要用阻塞式水位或两个可见写入阶段过渡。
- **本批合入并验收后才实施 Batch 3。** Batch 3 长截图保存用 §5.2 的 `PNGSource` 和同卷原子提交，向 §6 注册私有目录清理；剪贴板承接单槽后台回收。本批不设剪贴板像素阈值、不复用发布 PNG、不改变单次同步发布，也不重构画布移动。
- 不改视觉设计、光标/内联控件交互、配置界面和默认历史保留条数，不引入额外授权请求或自定义工作流。不改变现有窗口尺寸/缩放规则，也不承诺消除 Apple 内部缓存或增加由页内容决定的最远可拼长度。只复用已有提示渠道，规格不依赖另一会话的提示 UI 实现。此规格不修改 ADR、测试、源码或发布物。

## 源码改动清单

下表是实施落点；内部类型可按模块接口选择命名，但不能省略状态、所有权或验收。测试锚点另列于矩阵。

| 基线落点 | 实施内容 |
| --- | --- |
| [AnnotationRenderer.swift：严格合成](../Sources/AirSnipCore/AnnotationRenderer.swift#L55)、[绘制顺序](../Sources/AirSnipCore/AnnotationRenderer.swift#L169)、[模糊](../Sources/AirSnipCore/AnnotationRenderer.swift#L250)；[ImageCodecs.swift：RGBA 解码](../Sources/AirSnipCore/ImageCodecs.swift#L106)、[位图交付](../Sources/AirSnipCore/ImageCodecs.swift#L160)、[三轮模糊](../Sources/AirSnipCore/ImageCodecs.swift#L198) | 共享源像素映射和滤波定义；局部/分块取样、独立输出 backing；在 Batch 1 失败传播路径上复用规则。 |
| [CaptureOverlayController.swift：`AnnotationImage`](../Sources/AirSnipApp/CaptureOverlayController.swift#L105)、[`startPinAnnotation`](../Sources/AirSnipApp/CaptureOverlayController.swift#L354)、[`startStandaloneImageEdit`](../Sources/AirSnipApp/CaptureOverlayController.swift#L413)、[绘制](../Sources/AirSnipApp/CaptureOverlayController.swift#L1365)、[`magnifierPixel` / `drawMagnifierHUD`](../Sources/AirSnipApp/CaptureOverlayController.swift#L1616)、[`keyDown` 取色分支](../Sources/AirSnipApp/CaptureOverlayController.swift#L3964)、[`triggerRecaptureSelfUI`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4374)、[`blurredBackdropCGImage`](../Sources/AirSnipApp/CaptureOverlayController.swift#L834)、[`triggerLongshot` 裁片](../Sources/AirSnipApp/CaptureOverlayController.swift#L4600)；[SystemServices.swift：`CapturedScreenSnapshot`](../Sources/AirSnipApp/SystemServices.swift#L14)、[`captureAllDisplays`](../Sources/AirSnipApp/SystemServices.swift#L180) | 删预分配 RGBA、`rawBuffer` 及独立编辑重复底图；按源代号清局部和背景缓存，自截图不延用旧派生背景，局部读失败按 §1.1 降级。 |
| [CaptureOverlayController.swift：`captureAndPresentIsolatedWindow`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4404)、[`closeAllWindows`](../Sources/AirSnipApp/CaptureOverlayController.swift#L587)、[会话持有源](../Sources/AirSnipApp/CaptureOverlayController.swift#L176)、[`independentPinCrop`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4497)；[SystemServices.swift：单窗口请求](../Sources/AirSnipApp/SystemServices.swift#L155) | 脱离画布的取帧请求，复用 Batch 1 代号；退场清绿勾和拖拽状态，交付前解除旧像素所有权。 |
| [LongshotOverlayController.swift：释放](../Sources/AirSnipApp/LongshotOverlayController.swift#L186)、[滚轮](../Sources/AirSnipApp/LongshotOverlayController.swift#L477)、[循环/取帧](../Sources/AirSnipApp/LongshotOverlayController.swift#L503)、[重截](../Sources/AirSnipApp/LongshotOverlayController.swift#L849)、[手动采样](../Sources/AirSnipApp/LongshotOverlayController.swift#L938)、[终止](../Sources/AirSnipApp/LongshotOverlayController.swift#L1062)；[LongshotCaptureSource.swift：构建参数](../Sources/AirSnipApp/LongshotCaptureSource.swift#L36)、[取帧](../Sources/AirSnipApp/LongshotCaptureSource.swift#L196) | 等待只持有请求数据；手动按事件唤醒；输出准备与资源释放分阶段。 |
| [LongshotEngine.swift：画布存储](../Sources/AirSnipCore/LongshotEngine.swift#L1237)、[seed](../Sources/AirSnipCore/LongshotEngine.swift#L1268)、[逐行签名入口](../Sources/AirSnipCore/LongshotEngine.swift#L47)、[重访](../Sources/AirSnipCore/LongshotEngine.swift#L1417)、[拼接](../Sources/AirSnipCore/LongshotEngine.swift#L1819)、[补尾/撤销](../Sources/AirSnipCore/LongshotEngine.swift#L1975)、[导出/缩略图](../Sources/AirSnipCore/LongshotEngine.swift#L2024) | 双端行块、共享底栏、基于逻辑行的匹配和缩览、独立导出，不丢撤销。 |
| [ClosedPinHistory.swift：队列/写入槽](../Sources/AirSnipApp/ClosedPinHistory.swift#L115)、[关闭登记](../Sources/AirSnipApp/ClosedPinHistory.swift#L151)、[恢复](../Sources/AirSnipApp/ClosedPinHistory.swift#L251)、[同步等待](../Sources/AirSnipApp/ClosedPinHistory.swift#L319)、[完成/失败](../Sources/AirSnipApp/ClosedPinHistory.swift#L357)、[读取磁盘文件](../Sources/AirSnipApp/ClosedPinHistory.swift#L448)；[PinWindowController.swift：创建](../Sources/AirSnipApp/PinWindowController.swift#L60)、[单张关闭](../Sources/AirSnipApp/PinWindowController.swift#L103)、[恢复接纳](../Sources/AirSnipApp/PinWindowController.swift#L163)、[批量关闭](../Sources/AirSnipApp/PinWindowController.swift#L230)、[更新资产](../Sources/AirSnipApp/PinWindowController.swift#L593)、[临时任务](../Sources/AirSnipApp/PinWindowController.swift#L756) | 单张租约移交、非阻塞控制面、失败可重试、恢复/重关复用、可见贴图上限和软水位。 |
| [CaptureOverlayController.swift：`finishWithPin`](../Sources/AirSnipApp/CaptureOverlayController.swift#L542)、[`triggerPinOutput`](../Sources/AirSnipApp/CaptureOverlayController.swift#L4562)；[AppMain.swift：F3](../Sources/AirSnipApp/AppMain.swift#L624)、[贴图回调](../Sources/AirSnipApp/AppMain.swift#L713)、[`applicationShouldTerminate`](../Sources/AirSnipApp/AppMain.swift#L863)；[PinWindowController.swift：`saveOpenPinsOnQuit`](../Sources/AirSnipApp/PinWindowController.swift#L242) | 先确认接纳再退场；F3 拒绝不消耗；退出立即取消 helper，保全历史才能真正关闭在屏贴图。 |
| [SystemServices.swift：`writeEncodedImage`](../Sources/AirSnipApp/SystemServices.swift#L661)、[`saveImage`](../Sources/AirSnipApp/SystemServices.swift#L707)；[ImageCodecs.swift：文件 helper](../Sources/AirSnipCore/ImageCodecs.swift#L418)、[剪贴板 helper](../Sources/AirSnipCore/ImageCodecs.swift#L580)、[PNG 校验](../Sources/AirSnipCore/ImageCodecs.swift#L465)、[`compress` 候选路径](../Sources/AirSnipCore/ImageCodecs.swift#L652) | 票据、15 s 总期限、无损降级、`PNGSource` 与短提交门；两条 helper 通道共用监督与启动孤儿清理，不改变剪贴板候选规则。 |
| [SmokeTestRunner.swift：`runWindowCaptureChecks`](../Sources/AirSnipApp/SmokeTestRunner.swift#L45)、[`runCroppedPinStorageCheck`](../Sources/AirSnipApp/SmokeTestRunner.swift#L433)、[`verifyMagnifierLabels`](../Sources/AirSnipApp/SmokeTestRunner.swift#L2159)、[`run` 快照夹具](../Sources/AirSnipApp/SmokeTestRunner.swift#L2679)、[`verifyReorderedScreenshotToolbar`](../Sources/AirSnipApp/SmokeTestRunner.swift#L3150) | 烟测 5 处：替换 4 个快照构造；工具栏夹具改从 `cgImage` 读宽高。用于生成测试图或比对输出的像素缓冲仍可保留；窗口烟测保留 Batch 1 的真实会话登记。 |
| [CaptureCursorTests.swift：`CursorFixture.snapshot`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L1271) / [`colorSnapshot`](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L1281)、[ClipboardActionTests.swift：`testCaptureActionsDismissBeforePublishingAndEndAfterward`](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L61)、[TextAnnotationTests.swift：`AnnotationWindow` 初始化](../Tests/AirSnipAppTests/TextAnnotationTests.swift#L358) | 测试 4 个构造点去掉快照的 `rawBuffer`。与烟测合计 9 处（工具栏宽高两行算一处），维持原物理像素和测试坐标。 |
| [SmokeTestRunner.swift：历史目录夹具](../Sources/AirSnipApp/SmokeTestRunner.swift#L1592)、[`runFailedPinHistoryWriteCheck`](../Sources/AirSnipApp/SmokeTestRunner.swift#L1877)、[ClipboardPublicationTests.swift：helper 循环](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L327) | 更新明确改变的失败/回收断言，每轮超时等后台回收再进下一轮。 |

## 回归验收矩阵

实施后的自动化使用临时配置、临时目录、命名剪贴板或输出记录器；不写 `NSPasteboard.general`、不改真实用户设置/权限。时钟、落盘、读帧、像素分配和 helper 可注入可控适配器；用 continuation、进程事件或确定性门闩同步，**不要靠 sleep 猜竞争**。测试故障注入点必须经过正式入口和提交判定，不能用假成功跳过所有权。除替换明确过时的断言外，现有全量相关回归仍需通过。下表是自动化验收条件，不替代文末的实机观测。

| ID | 操作/注入 | 必须观察到 |
| --- | --- | --- |
| A1 | 开 `1200×30000` 及 `2880×30000` 测图做窗口化/全屏贴图标注、独立编辑、孤立窗口编辑；文字输入、箭头、矩形、编号、光效后输出。沿用[窗口化底部标注](../Tests/AirSnipAppTests/PinDisplayTests.swift#L176)、[独立长图尺寸](../Tests/AirSnipAppTests/TextAnnotationTests.swift#L224)和[孤立窗口入口](../Tests/AirSnipAppTests/CaptureCursorTests.swift#L236)。 | 构造、首绘、拖动到滚览底部及矢量输出对**源**整图 RGBA 分配次数均为 0；最终分辨率、原坐标、文字、透明边角、DPI 与现有规则一致。整幅生产导出允许一份目标 backing，不因窗口裁掉不可见原图。 |
| A2 | 用高频细线/点脉冲测全分辨率分块接缝和 1:1/近 1:1 的局部预览；用平滑渐变、透明过渡和圆角测高缩比拟合（含半径不足 1 显示 px）。补非整数选区原点、部分出界、右/下边、滚览、多倍率；在应绘制区域注入源区/渲染块失败。 | 严格导出与全分辨率参考一致，物理半径 ≤96；裁片与标注使用同一实际像素原点，不错 1 px。近 1:1 比对带光晕精确重投影；高缩比验边界/圆角、无扩糊及低频/视觉容差。失败不交付、不离开编辑，OCR/长截图保持原像素。 |
| A3 | 同一幅图不断重绘、撤销再恢复相同模糊；快拖过几千点、改变块/屏幕/原图，在旧任务挂起时清退。记录 cache bytes、访问次数和每个任务的临时字节。 | 等价结果命中；存储 ≤16 MiB、局部工作 ≤32 MiB/渲染，最多一个运行加一个待处理的最新请求，无旧几何假遮盖和退场后回填。 |
| D1 | 两个 `2880×1800` 及不同倍率/负原点的显示器；跨屏移动、放大/拾色、框选或转长截图，验证四边/角落。使局部读失败，测裸 `C` / `Shift+C`、放大镜；自截图前后使用不同颜色/背景。 | 不预建整屏 RGBA；只物化实际区域，拾色总缓存 ≤256 KiB，11×11 边缘值正确。取样失败不写板、不闪勾、不报「已复制」，放大镜显示占位。自截图后不使用旧采样/背景；终止及在途选窗语义按 Batch 1 与 §1.1。 |
| L1 | 挂住初始源建立、首帧、自动取帧、回退匹配或重截的 await，各做一次终止、再交付成功和错误；对窗口请求 A 作废后发 B，晚回 A。扩展[既有会话测试](../Tests/AirSnipAppTests/LongshotLifecycleTests.swift#L131)。 | 旧调用挂起时会话/旧画布可释放；回调前面板、数据及监听都已清，缩略图为空；结果内容独立。一场交付 0 或 1 次（按成功/清理语义），迟到状态不可清 B 的忙标志或影响新会话。 |
| L2 | 对已确认多段的画布分别令输出分配失败和像素交付失败；合成成功前弱引用看画布，随后成功重试。另跑失权只可导出、挂起后撤销、长图保存取消。 | 失败保留确认内容、预览与重试资格，不输首屏；成功「作废 → 独立输出 → 释放 → 回调」。取消保存不撤销同步复制，回调时无旧画布。 |
| L3 | 跑[上下拼接撤销](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L662)、[底栏/侧栏](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L448)、[重置](../Tests/AirSnipCoreTests/AirSnipCoreTests.swift#L346)，补静止刷新重叠、近高度上限、多次重访和可见补尾的字节级序列对照。 | 逐步高度、偏移/歧义、段数、收尾及导出字节与基线匹配；撤销先补尾后段，只恢复该段前的底栏，不倒滚重叠刷新；`seed` 不留旧的块或撤销链。 |
| L4 | 合成 N 和 2N 等长向上步（帧宽/单步行数固定），统计实际新分配并搬运的像素字节；重复同一底栏 60 步再用每步只变一行的底栏；频繁在块交界重访、首帧和收尾生成缩略图。 | 向上新增像素拷贝量随新增行数线性增长，旧全图复制计数为 0；恒定底栏共享一份，单行变化只增量保存变化行及有限块粒度的字节。重访无整幅临时 RGBA；缩略图 ≤160×420，正式导出只有一份独立完整输出分配。 |
| L5 | 虚拟时钟推进 30 s 空闲；覆盖触控板/惯性、合成滚轮、清任务同时到事件、暂停/撤销/限高/失权。未点授权、点授权后进系统设置再切到第三方应用（iSnip 仍 inactive）、权限仍无/获权和退场时各投递 workspace 通知。 | 首帧后的正常空闲无唤醒/取帧；活动最多一路且不快于 100 ms，截止后停止新请求。仅点击授权且需要权限时注册，离开设置复检一次即注销；获权或退场无残留监听，不越过 Batch 1 原有续截限制。 |
| H1 | 同时挂起后台历史写盘和 F3 读取/接纳，在主线程关一张再 `closeAll`；在放开适配器前要求主线程处理一个新事件并完成另一项只读交互。再交错写完、F3、设置及退出，结合 [F3 顺序](../Tests/AirSnipAppTests/PinHistoryPerformanceTests.swift#L8)和[退出中的未显示恢复](../Tests/AirSnipAppTests/PinHistoryPerformanceTests.swift#L26)。 | 关闭不等 I/O 或排队写回，主线程事件正常，历史队列无主线程同步等待；单张窗口/图移交，后台单张写，不构造或持有整批窗口/快照；请求顺序、拒绝未消费、无重入重复关闭/回调。 |
| H2 | 同时打开数张无备份普通贴图，其总字节超过水位，再卡住历史写盘逐张关闭；跑历史关闭/失败/正在编码、`pinHistoryLimit == 0`、一张/第二张超额图。用真实截图标注触发窗槽或超额保护拒绝，腾出位置后重试并检查 F3 未消费。 | 正常可见图不计历史水位；只有移交后的历史像素计一次，关闭不等盘。合法单超大图可接纳，不必预写盘。拒绝保留草稿/撤销和复制身份、不退场；接纳才退场并显示贴图。 |
| H3 | 从旧清单读取普通图、宽色域透明图及带原文记录；F3 后仅移动再关，在同卷可复用、跨卷直接恢复/重关、改像素后再关各跑一次。复用[旧清单与同秒命名](../Tests/AirSnipAppTests/ClosedPinHistoryTests.swift#L7)及[恢复超大贴图](../Tests/AirSnipAppTests/PinDisplayTests.swift#L9)。 | 同卷可复用时重关编码次数为 0；跨卷不迁入私有资产库，重关正常写盘，失败可经私有区/内存重试。位置、原文、像素和新日期/根路径正确；只清无引用的应用文件，不误删同名外部文件。 |
| H4 | 以历史上限 2 依次关闭 3 张，最后一张写目标失败；分别注入暂存成功/失败、清单提交失败、卷重挂，夹一轮 F3 消费/重关与设置变 0 再启用（[已有顺序回归](../Tests/AirSnipAppTests/PinHistoryPerformanceTests.swift#L46)）。 | 仍只有最新两条可恢复，失败的新条在首位，恢复来源为有效私有副本或内存；不救回已淘汰条目。稍后完成的旧写不能重生；无误删、无错误成功、失败后仍有告知和重试。 |
| H5 | 带超过历史上限的在屏贴图、旧历史及活跃截图/长图尝试退出。分别让目标不可写而私有区成功、两处都失败，或持久清单提交失败；让进度超过 1 s 后再返回，恢复磁盘再试。 | 先结束活跃会话；持久化确认前不关窗、不超限淘汰。成功后冷启动能 F3 找到保留条目；失败 `reply(false)`，原窗口仍完整可见、无重复条目，旧历史未被拟定淘汰，进度 Toast 已撤掉；回复一次，可恢复后重试。 |
| C1 | 在 PNG 文件优化测试中分别卡住两个阶段，观察目标每次都等于原 PNG；两阶段成功后再正常结束。对照[文件参数与完成测试](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L382)和[长截图保存/取消语义](../Tests/AirSnipAppTests/ClipboardActionTests.swift#L116)。 | 目标从原图一次原子切换到最终较小有效候选，尺寸/DPI 正确；无中间量化图；开关关闭和 JPEG/WebP 不起优化，长截图与普通保存仍保持各自既有复制边界。 |
| C2 | 两常规槽已满、一槽在用时总字节超额、空闲时提交超额大长图/XDR PNG；独占未回收时再派发。模拟阶段单独均短于 15 s 但合计超期；阶段 1 缺失、exit 99、与原版等大/更大、损坏或 FIFO，再让阶段 2 有/无有效收益。 | 常规共 ≤256 MiB/最多 2 路；空闲容许 1 超额独占，回收前仍占用。总期限内才允许提交。阶段 1 无合格产物，阶段 2 读私有原版；仅最终有效且更小才替换，其他留可读原版，无中间写入。 |
| C3 | A 优化后挂在提交前，由 B 通过别名或同路径保存不压缩/预算不足的 PNG；另跑外部原地改动（size/mtime 可检测）、换文件、删除、卷/目录变化，以及 `replaceItemAt` 不能使用而安全降级的路径。 | A 不覆盖 B 或已检测到变更的目标，不重建已删文件。只有匹配版本/指纹且未超期才能换；原子降级保留权限，无误删。主线程不等后台门。 |
| P1 | 用[已有进程夹具](../Tests/AirSnipAppTests/ClipboardPublicationTests.swift#L244)跑成功、超时、TERM 后仍有后代、启动失败、迟延回收和快速重复；退出时同时挂住历史写入与两类 helper，覆盖历史成功和 `reply(false)`。冷启动模拟已注册无主目录、活跃归属及持久历史备份。 | 退出入口即杀组，宽限 30 ms、短等 ≤500 ms，helper 不否决退出；取消退出时旧 helper 不提交。剪贴板成功只 +1，超时单槽等回收再测下一用例，迟到不写板；应用继续运行时监督正常回收，启动只清注册且无主的临时目录。 |

### 必要实机观测（不能由代码计数替代）

- **M1：像素与 GPU/合成表面。** 同 Mac、相同显示配置和图片，比较基线与实现：双屏 Retina（含 1×/2× 混接），`1200×30000`、`2880×30000` 拟合、滚到尾部、加文字/模糊、导出、退场。用 Instruments 的 Allocations/VM Tracker、应用和 WindowServer 内存/表面观测，记录显示分辨率、峰值及 10 次循环后空闲稳定量。合成表面尺寸必须随可见窗口×倍率而非跟图高增长；除原图和一次输出外，若出现随图高/屏幕数增加的额外整幅 backing 或重复循环后继续增长，不得仅凭单元测试判通过，须定位提供者或系统缓存。系统缓存短期不归零不是会话仍持有对象的证据。
- **M2：关闭/F3 与磁盘。** 用一张约 330 MiB 的合法原图、几张 137 MiB 级图、外接/慢目标或注入写盘卡住；观测主线程采样、历史字节台账、实际峰值和调用返回、F3 恢复顺序及新旧文件内容。关闭期间不得有等待磁盘/队列的主线程栈，已有内容在压力/断盘下仍按上限可恢复。释放窗口后，除了已核实归属的待写/失败副本、当前可见贴图和系统缓存，不留整批图或窗口。
- **M3：空闲与资源。** 首帧完成后手动长截图静置 30 s，回归上述事件，再反复开/关会话与 helper 超时。用 Instruments 的唤醒/线程观测及 PID、FD、私有目录快照核对：无原每秒约 10 次的定时空转；常驻应用热键保留，临时 Carbon、全局/本地事件监听、取帧任务或确认/权限定时器全部回到启动前数量。可选子进程清理完成后，组、FD 和临时目录回到基线；故障时区分有主的历史重试备份和无主遗留临时文件。报告可复现输入、次数、变化量及未验证项，不把估算写成实测。
