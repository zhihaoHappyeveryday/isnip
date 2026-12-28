# 长截图侧边预览窗高清化设计规格（Longshot Preview Sharpness）

**状态**：全部 3 张 Ticket 已完成，双轴复审、三大隔离门禁与同口径 Release 实测均通过（代码最终提交 `16d936b`）
**目标分支**：`refactor/remove-translation`（基于 `50e596f`）
**执行清单**：[docs/longshot-preview-sharpness/README.md](longshot-preview-sharpness/README.md)

---

## 1. 第一性原理与实证诊断

### 1.1 现状物理约束（代码实证）
- 侧边预览窗固定宽 `156 pt`（扣除内边距 `7 pt × 2` 后实际内容画布宽 `142 pt`），高 `previewH = min(max(200, 选区高), 屏幕高 - 80)`（内容高 `previewH - 14 pt`，常见 `500–1300 pt`），`ignoresMouseEvents = true`。
- 在 2× Retina 屏上，预览内容区对应的真实物理像素槽位为 **`284 px` 宽 × `1000–2600 px` 高**。
- 当选区左右留白均 `< 176 pt`（`156 + 20`）时，系统不创建 `previewWindow`，但初始化与滚动回调仍照常生成缩略图。

### 1.2 模糊的两类根因
1. **实现欠采样（本次彻底解决）**：
   - 缩略图上限写死 `160 × 420 px`（忽略预览窗真实高度与 `backingScale`）：首屏即被放大近 `1.8×`，滚到 6 屏时受 `420` 高度上限挤压宽度仅剩 `~88 px` 再拉回预览框，造成 `~3.2×` 拉伸模糊。
   - 采样为单点最近邻（无抗锯齿），细横线与小字笔画随机丢失或产生强锯齿。
   - 经 `PixelBufferRGBA.makeCGImage()` 生成图片时额外复制 2 份整块缓冲（原数组 + 预乘副本 + `Data` 副本）。
2. **几何物理极限（明确边界，不违背产品心智）**：
   - 在整图全览（`scaledToFit`）模式下，10 屏以上受限于 `142 pt` 窄条物理宽度，文字自然缩成细线；此外框选很矮区域（如 `220 pt` 聊天框）时，预览窗本身只有 `220 pt` 高，分辨率上限自然贴合其实际物理高度。

### 1.3 M1 Release 采样预演实测（基线参考）
测试条件：Apple M1，`swiftc -O`，输入宽 `1600 px`，输出上限 `284 × 1600 px`，行优先访问：

| 场景 | 输出尺寸与单份内存 | `2×2` 行优先 | `3×3` 行优先 | `4×4` 行优先 | 全区域 Box |
|---|---|---:|---:|---:|---:|
| 1–2 屏（`1600×2000`） | `284×355`（`0.38 MB`） | `0.58 ms` | **`0.92 ms`** | `1.33 ms` | `4.12 ms` |
| 6 屏（`1600×9600`） | `267×1600`（`1.63 MB`） | `3.24 ms` | **`4.35 ms`** | `5.65 ms` | `14.42 ms` |
| 15 屏（`1600×24000`） | `107×1600`（`0.65 MB`） | `2.08 ms` | **`2.93 ms`** | `5.33 ms` | `21.60 ms` |

---

## 2. 已拍板的设计决策（Q1–Q5）

| 决策项 | 结论 | 核心理由 |
|---|---|---|
| **Q1 显示形态** | 保持「整张长图全览（`scaledToFit`）」与现有 `156 pt` 宽度 | 维持既有全局进度感与左右留白门槛，专注修净欠采样与锯齿。 |
| **Q2 跳过范围** | 仅在系统自动不创建 `previewWindow`（左右留白均 `< 176 pt`）时全程跳过，不新增手动开关 UI | 零 UI/配置复杂度，覆盖全屏/宽选区场景，结束即释放零常驻。 |
| **Q3 分辨率上限** | 按预览窗内容区物理像素对齐，安全硬顶 **宽 `≤ 426 px`、高 `≤ 2400 px`** | MacBook 2×（`≤ 1.75 MB`）与 27 寸 5K 2×（`≤ 2.60 MB`）均能对齐 Retina 清晰度，同时防止极端竖屏爆内存。 |
| **Q4 采样与线程** | 行优先自适应 `min(3, span)`（每轴最多 3 点）超采样 + 单份零拷贝预乘 `Data` 直出 `CGImage`，主线程同步更新 | 复杂度只跟缩略图像素相关（`< 5 ms`，不随总高膨胀），零后台状态机，不破坏现有同步测试断言与 `StitchedRows` COW 唯一引用。 |
| **Q5 文档策略** | 不改 `GLOSSARY.md`、不新建 ADR，仅在关键采样代码留简短权衡注释 | 未引入新用户领域概念，改动集中在两处且可逆，避免文档噪音。 |

---

## 3. Shift-Left Pre-Mortem：已识别的 7 个隐晦陷阱与防线

| # | 隐晦假设 / 脏边界 | 静默翻车表现 | 代码防线 |
|---|---|---|---|
| **1** | `LongshotRaster.row(sy)` 返回非零 `startIndex` 的 `ArraySlice<UInt8>`（`StitchedRows` 每页 16 行，仅第 0 行从 0 开始） | 直接 `row[sx]` 越界崩溃；或 `withUnsafeBufferPointer` 后多加 `startIndex` 读穿内存 | 统一通过 `row.withUnsafeBufferPointer` 从 0 基址读取，顺带消除每像素边界检查 |
| **2** | 非整数缩放比（如 `700 → 284` = `2.46×`）下相邻列/行 `span` 在 `2` 和 `3` 交替 | 写死除以 `9` 会让 `span == 2` 的列/行多除 `1.5×`，整张预览图出现周期性暗色竖/横条纹 | 预计算每列真实采样数 `kx ∈ {1,2,3}` 与偏移，每行按真实 `ky ∈ {1,2,3}` 采样，严格按 `Int32(ky * kx[tx])` 四舍五入除法 |
| **3** | 半透明像素先平均直通 RGB 再预乘，或 `Data` 转 `CFData` 隐式拷贝 | 半透明边发黑（如 `(255,0,0,255)` 与 `(0,0,0,0)` 算成 `(64,0,0,128)`）或违反 `RGB ≤ A`；内存多一份拷贝 | 累加时 `a == 255` 零乘法快路径，`a < 255` 先预乘再累加（`a == 0` 跳过），恒满足 `RGB ≤ A`；本机已实证 `Data(count:) → as CFData → CGDataProvider → CGImage` 三指针完全一致（真零拷贝） |
| **4** | `init()` 先于 `setupWindows()` 执行；异常显示器 `backingScale` 可能 `≤ 0` 或非有限值 | 用 `previewWindow != nil` 判断跳过会导致常规会话开窗瞬间白屏一帧并破坏 `$thumbnailImage` 首帧单测；异常 scale 算出 `0` 尺寸 | 抽纯布局函数 `previewSpec(screenFrame:viewportTopDown:backingScale:)` 在 `init()` 一次性算出 `PreviewSpec?`（含 `frame` 与 `thumbnailMaxSize`），`init` / `setupWindows` / `refreshPreview` / `invalidateThumbnail` 共用；`scale` 钳制 `isFinite && > 0 ? scale : 1.0` |
| **5** | `makeThumbnail` 为 `public` 接口，旧单测断言精确舍入尺寸，且外部可能传超大参数 | 更改舍入公式破坏既有测试（`320×960 → 140×420`）；超大 `maxWidth/maxHeight` 引发 `tw * th * 4` 乘法溢出 trap | 保留原 `scale / tw / th` 舍入公式；参考 `LongshotOutput.init?` 增加 `multipliedReportingOverflow` 检查 |
| **6** | `accept(.still)` 在像素 0 变化时（手动滚完停顿 `0.85 s` 轮询 ~8 次、到底判定 3–4 次）仍调用 `invalidateThumbnail()` | 高清化后静止期间无意义空烧 CPU 并反复上传 `1.7–2.6 MB` 纹理，连带触发控制条 SwiftUI diff | 在 `LongshotCanvas` 新增只增版本令牌 `ContentVersion(lineageID: UUID, revision: UInt64)`（仅像素真实变化时递增，且 `matchSnapshot()` 保留 `lineageID`），控制器对未变化版本直接跳过重算 |
| **7** | `restartFromStart` 创建全新的 `LongshotCanvas` 实例，且常规 `processFrame` 每帧通过 `matchSnapshot()` 创建新画布对象 | 仅比对递增数字会在重截时撞车；仅用 `ObjectIdentifier` 又会让每帧 `matchSnapshot()` 失效去重 | `ContentVersion` 将 `lineageID` 放在 `CanvasState` 内：`matchSnapshot()` 延续同一 `lineageID` 保住静止去重，`restartFromStart` 新建画布产生新 `lineageID` 必触发刷新 |

### 已核对无坑项与正常边界
- **`StitchedRows` COW 零劣化**：同步 `makeThumbnail` 返回前释放 `LongshotRaster`，不会触发 `pagesCopied` 额外页拷贝。
- **已验证无冲突**：副屏负坐标、`seed + visibleTailRows` 跨段读取、极细长图 `tw == 1`、`1:1` 无需缩小精确复制、与导出一致的 `sRGB` 色彩空间。
- **正常物理边界**：框选很矮区域（如 `220 pt` 聊天框）时，`previewH` 保持 `min(max(200, 选区高), 屏幕高 - 80)`，高清上限贴合其真实窗口高度（如 `~412 px`），属正常行为。

---

## 4. 验收标准（AC）与完成定义（DoD）

### AC（验收标准）
- **AC-1 形态与物理像素对齐**：保持整张全览与 `156 pt` 宽度、无新增 UI 开关；有预览窗时按 `maxWidth = min(426, ceil(142 × scale))`、`maxHeight = min(2400, ceil((previewH - 14) × scale))` 对齐（异常 `scale` 回退 `1.0`）。
- **AC-2 抗锯齿高清与边界正确**：保留 `makeThumbnail(maxWidth:maxHeight:)` 签名与舍入公式；1:1 场景精确复制不模糊；缩小场景采用行优先 `min(3, span)` 自适应超采样、精确 `ky × kx[tx]` 除数（无暗条纹）、预乘优先（无黑边、`RGB ≤ A`）、零拷贝单份 `Data` 直出与溢出保护；1 px 细横线高倍率缩小后稳定保留对比度。
- **AC-3 跳过、去重与零常驻**：左右留白均 `< 176 pt` 时不建 `previewWindow` 且全程 `thumbnailImage == nil`；无像素变化的 `.still` 与无新增行 `stopWhenStill` 零重算；有像素变化、`undoLast`、`restartFromStart` 必刷新；结束会话 `thumbnailImage` 归 `nil` 且弱引用可释放，零后台常驻、零额外 COW 页拷贝。
- **AC-4 性能与瞬时内存约束（M1 Release）**：1–2 屏 `≤ 1.5 ms`、6 屏峰值 `≤ 6 ms`、15 屏（`24,000 px`）`≤ 5 ms`；单帧仅分配单份 `Data`（MacBook 2× `≤ 1.8 MB`，5K 2× 硬顶 `≤ 2.6 MB`）。
- **AC-5 严格范围红线**：不改 `GLOSSARY.md`、不新建 ADR、不碰 OCR、`Info.plist`、`CHANGELOG.md`、Settings 与本机 `/Applications/iSnip.app`。

### DoD（完成定义）
- **DoD-1 收敛提交**：仅改核心画布、长截图预览控制器及对应单测与本次规格/票据文档，在 `refactor/remove-translation` 按票绿灯提交，工作区干净。
- **DoD-2 新增单测全绿**：`AirSnipCoreTests` 与 `AirSnipAppTests` 全覆盖上述所有 AC 与 7 个预演陷阱。
- **DoD-3 三道隔离门全绿**：独立临时 `HOME`/`CFFIXED_USER_HOME`/`TMPDIR` 下跑通全量 `swift test`、`python3 scripts/test-release-policy.py`、`sh scripts/test-app-smoke.sh`。
- **DoD-4 双轴复审通过**：Standards + Spec `code-review` 无阻塞问题。
- **DoD-5 实证回填**：同机 Release 改造前 vs 改造后实测数据回填至本规格第 5 节与票据文档。

---

## 5. Release 实证对照（`50e596f` vs `16d936b`，Apple M1）

测试环境：Apple M1，隔离临时 `git worktree` + 隔离 `HOME`/`TMPDIR`，`swift test -c release`，真实 `LongshotCanvas` 与 `LongshotSessionController`（15 次中位数，测试图含每 18 px 一条 1 px 深色细线、背景 245、线色 25）：

### 5.1 预览分辨率、细线对比度保留与耗时对照

| 场景 | 改前 `50e596f`（单点最近邻 + 3× 缓冲） | 改后 `16d936b`（`3×3` 抗锯齿 + 单份零拷贝） | 实测结论 |
|---|---|---|---|
| **6 屏实际生产路径**（`1600×9600`） | 输出 `70×420`（`0.11 MB`），细线仅存 **`20 / 420`** 行（96% 丢线），耗时 `0.12 ms` | 输出 **`269×1612`**（单份 `1.65 MB`），细线存 **`270 / 1612`** 行，耗时 **`5.38 ms`** | 有效像素 **`14.7×`**，细线保留 **`13.5×`**，满足 AC-4（`≤ 6 ms`、`≤ 1.8 MB`） |
| **1–2 屏 MacBook 2×**（`1600×2000 → 284×355`） | 同分辨率下细线 `19 / 355`（硬锯齿 `minLuma=25`），`0.38 ms` | 细线 **`61 / 355`**（平滑抗锯齿 `minLuma=172`），**`1.23 ms`**，`0.38 MB` | 细线保留 **`3.21×`**，满足 AC-4（`≤ 1.5 ms`） |
| **6 屏同分辨率对比**（`1600×9600 → 269×1612`） | 细线 `89 / 1612`，`1.89 ms`（3× 缓冲） | 细线 **`270 / 1612`**，**`5.38 ms`**（单份 `1.65 MB`） | 同尺寸细线保留 **`3.03×`**，消除 2 份冗余缓冲拷贝 |
| **15 屏极限高度**（`1600×24000 → 107×1612`） | 细线 `89 / 1612`，`0.83 ms` | 细线 **`269 / 1612`**，**`3.42 ms`**，`0.66 MB` | 总高翻 `2.5×` 耗时反降（`5.38 → 3.42 ms`），实证 `O(thumb_pixels)` 恒定上限，满足 AC-4（`≤ 5 ms`） |
| **5K 2× 安全硬顶**（`1600×12800 → 284×2272`） | 细线 `124 / 2272`，`2.87 ms` | 细线 **`385 / 2272`**，**`8.21 ms`**，`2.46 MB` | 细线保留 **`3.10×`**，单帧峰值满足 `≤ 2.6 MB` |

### 5.2 会话跳过、去重与三门禁实证
- **真实 2× Retina `LongshotSessionController`（`800×1800` 首帧，`scale=2.0`）**：
  - 常规选区：`160×360` → **`284×639`**（物理像素 1:1 对齐，像素量 `3.15×`）；
  - 过宽选区（无预览窗）：`160×360` → **`nil`**（全程跳过，0 计算、0 内存）。
- **静止帧去重、从头重截与零 COW 页拷贝**：
  - `AirSnipAppTests` 实证无像素变化 `.still` 保持同一 `CGImage` 实例（`===`），有像素变化静止帧、`undoLastSegment` 与 `restartFromStart` 均刷新为新实例，结束会话弱引用即时释放归 `nil`；
  - `AirSnipCoreTests` 实证 `makeThumbnail` 同步返回后释放光栅视图，后续拼接 `rowStoragePagesCopied` 增量为 **`0`**。
- **双轴 `code-review`（`50e596f..16d936b`）**：Standards 与 Spec 双轴均通过，0 阻塞问题、0 越界改动，全部非阻塞打磨项已于 `16d936b` 合入。
- **三道隔离验证门（全部通过）**：
  1. `python3 scripts/test-release-policy.py` → `release-policy: ok (iSnip v1.0.17, build 43)`；
  2. 全量隔离 `swift test` → `AirSnipCoreTests` `143` 项（`8` skipped）+ `AirSnipAppTests` `473` 项（`14` skipped）= **616 项执行、0 失败**；
  3. 隔离 `sh scripts/test-app-smoke.sh` → Release arm64 构建 + 严格深度签名 + `PackagedSmokeTests` → **`smoke-test: ok (iSnip v1.0.17)`**。
