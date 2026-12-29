# 全仓三层减码实测账本与 Shift-Left 排雷基线（2026-12-29）

**日期**：2026-12-29
**锚定提交**：`refactor/remove-translation@9d9c720`
**主机环境**：Apple M1（`arm64`，8 核，16 GiB RAM），macOS 27.0.1（`26A434`）
**官方标尺**：`python3 scripts/measure-baseline.py`

> 本文记录 2026-12-29 对“能否在不破坏现有能力的前提下删掉一半代码库”做的全仓只读实证盘点、历史增长归因、三层减码天花板与 9 项 Shift-Left 排雷实证，作为 [ADR 0009](../adr/0009-zero-break-slimming-ceiling.md) 与 [零破坏瘦身规格](../zero-break-slimming-spec.md) 的一手证据库。

---

## 1. 官方标尺基线（`9d9c720`）

| 目录 | 文件数 | 物理行 | SLOC | 空行 / 注释占比 |
|---|---:|---:|---:|---|
| `Sources/` | 47 | 30,417 | 26,996 | 空行 2,803 (9.2%) / 注释 618 (2.0%) |
| `Sources/AirSnipCore/` | 18 | 9,313 | 8,206 | 空行 874 / 注释 233 |
| `Sources/AirSnipApp/` | 29 | 21,104 | 18,790 | 空行 1,929 / 注释 385 |
| `Tests/` | 46 | 30,195 | 27,918 | 627 个 XCTest 方法（含 23 处 `XCTSkip`） |
| `scripts/` | 7 | 689 | 584 | — |
| `docs/` | 74 | 3,997 | — | — |

### 历史演化归因（为何当前为 30,417 行）

- **上游原版 `zzusec/isnip` v0.3.19（`e1a6a90`）**：`Sources/` 16 文件 / `18,460` 行；剔除当时的 `SmokeTestRunner.swift`（803 行）与 `SelectionTranslationController.swift`（210 行）后，原版基线本身已达 **`17,447` 行**（已高于当前 50% 目标线 `15,208` 行）。
- **2026-12-10 Stage 3 瘦身收口（`3863ace`）**：将 `SmokeTestRunner` 移入 `Tests/` 并清理旧迁移与未启用实验后，`Sources/` 压至 `25,100` SLOC（−11.6%）。
- **Stage 3 → `9d9c720` 增量归因**：
  - v1.0.17 OCR 故障救援（`3863ace → 42902c8`）：`+2,064 / −339`（净 `+1,725` 行）
  - 移除内置翻译（`42902c8 → 269ddbe`）：`+72 / −994`（净 `−922` 行）
  - 内存与流畅度优化（`269ddbe → 50e596f`）：`+1,266 / −366`（净 `+900` 行）
  - 长截图预览高清化（`50e596f → 3f5bed5`）：`+266 / −39`（净 `+227` 行）
  - 标注选区边界约束（`3f5bed5 → c49a856`）：`+165 / −42`（净 `+123` 行）
  - 截图首帧光标 WindowServer 同步（`c49a856 → 9d9c720`）：`+92 / −7`（净 `+85` 行）

---

## 2. 三层减码天花板实测（47 个源码文件全覆盖）

| 源码分桶 | 文件数 | 物理行 (SLOC) | Tier 1 严格零测改去重 | Tier 1b 生产无用/空转（含测试重建） | Tier 2 放宽防线/优化/手绘 UI | Tier 3 整块产品功能可裁空间 |
|---|---:|---:|---:|---:|---:|---|
| 1. 截图遮罩 + 矢量标注 + 手绘 UI（`CaptureOverlayController` 6,325L 等） | 11 | 10,135 (8,955) | 325–490（Shift-Left 校准后 ~280–420） | 0 | ~1,500–2,400（5 层隔离、120Hz 放大镜光栅、17 矢量图标、手绘 chrome、Magpie 控件、ToastHUD） | 放大镜 ~534 / 模糊 ~470 / 文字 ~449 / HSV 取色器 ~234 / 序号 ~187 / 弯箭头 ~174 等 |
| 2. 长截图 + 编解码 + 辅助进程（`LongshotEngine` 2,283L、`ImageCodecs` 1,418L 等） | 14 | 7,570 (6,706) | 171–214（Shift-Left 校准后 ~150–190） | **+444**（`rowHash` 45 + 同步旧压缩/死摘要 ~155 + 空转 `LongshotROI` 250 − 重叠） | ~1,700–1,750（外部化 WebP ~600、PNG 校验 ~240、POSIX 投递 ~225、缩略图 ~145、StreamingPNG 122、Workspace ~120、COW 分页 ~115、SIMD/cache ~100 等） | 整套长截图 ~5,020 / WebP 导出 ~672 / 智能 PNG 压缩 ~620–900 / 长截图回滚与 AX 追踪 ~1,080 |
| 3. 贴图 + OCR + 设置 + 主控/系统（`SettingsWindowView` 2,037L、`PinWindowController` 1,912L 等） | 22 | 12,696 (11,321) | 186–263（Shift-Left 校准后 ~170–240） | **+7**（测试专用 `ClosedPinHistory.remember` 重载 7L） | ~3,300–3,500（OCR 进程外救援 ~1,320、贴图历史加固 ~660、ADR 0005 冷存 ~485、Save/PanelEvidence ~307、ADR 0008 异步剪贴板 ~265、OCR 并行分块 ~130 等） | OCR 救援 ~1,320 / 贴图磁盘历史 ~1,275 / 工具栏拖拽排序 ~420 / 可逆标注 ~340 / 自动更新 ~290 / 设置搜索 ~260 / 双语 ~235 / 文字贴图 ~155 |
| *(含 16L `FeedbackTiming.swift`)* | — | *(计入桶 1)* | — | — | — | — |
| **全仓 `Sources/` 合计** | **47** | **30,417 (26,996)** | **~600–850**（校准后） | **+455**（含删 `LongshotCaptureSource.raster`） | **累计含 T1 ~7,600–9,000 (25%–30%)** | **跨过 50%（≥15,209 行）唯一途径** |

---

## 3. Shift-Left 排雷实证（9 项关键发现）

1. **`LongshotROI` / `probeScrollMovement`（~250 行）实锤为空转废弃链路**：经 `git show 2bd77c5` 与 `LongshotOverlayController.swift:892-908` 逐行核验，早帧拼接因灰色占位行在 `2bd77c5` 被撤回，现役代码唤醒后额外截一帧（`probing: true` 跳过 `usesNestedViewport` 写入）并直接丢弃像素，返回 `true` 什么也不做、返回 `false` 仅自毁探针，随后无条件在 `observeScroll(..., firstDeadline: deadline)` 等满 `settleMilliseconds` 重新抓帧。
2. **`LongshotLifecycleTests.swift:961` 混合现役与废弃断言**：`testRandomROIConfigurationMatchesPointAndPixelGrids` 前半段测试 80 组随机 `LongshotCrop` 几何（现役），后半段才测 `geometry.roi`；须保留前半段并更名，只删后半段与其余 5 个纯 ROI 测试。
3. **同步旧压缩 API 的全部 4 处测试依赖与双工具验证缺口**：`SmokeTestRunner.swift:79`（窗口透明圆角）、`SmokeTestRunner.swift:2174`（`checkPNGTools`）、`AirSnipCoreTests.swift:1150` 与 `L1865`（2× Retina 144 DPI）均依赖已退役同步压缩接口；且现役 `PNGFileDelivery.finished` 仅返回 `.replaced`/`.keptOriginal`，测试重建时须注入 `helper:` 计数确认 `pngquant` 与 `oxipng` 双工具均被真实拉起，同时测 `PngSmartCompressor.clipboardPNG`。
4. **`ClosedPinHistory.remember(_ snapshots:/_ snapshot:)`（L331–337，7 行）纯测试调用**：生产仅在 `PinWindowController.swift:341` 调 `remember(_ transfer:)`，可从 `Sources/` 删除并在 `Tests/` 以 6 行扩展无损承接 14 处调用。
5. **`LongshotCaptureSource.raster(_:)`（25 行）完全可由 `PixelBufferRGBA(cgImage:)` 吸收**：两者同绘 8-bit sRGB `premultipliedLast`；为 `PixelBufferRGBA` 增加不透明 `alphaInfo` 跳过反预乘循环（+3 行）逐字节等价且全仓提速，彻底删除 `LongshotCaptureSource.raster` 并更新 `IrregularLongshotTests.swift:153, 270`。
6. **`MagpieDesignSystem.swift` 显式 `init` 不可误删**：5 个结构体含 `@Environment`/`@State` `private var`，删除显式 `init` 会令合成 `init` 降为 `private` 导致跨文件编译失败；仅删 `.secondary`/`.warning`、`customHelpText`/`helpText:`、`MagpiePalette.init(isDark:)` 并合并 `MagpieSettingRow` 双 init。
7. **`AnnotationRenderer.drawSelectionGizmos` 等 3 处 `public` 外壳可直接删除**：全仓 0 调用且底层参数 `AnnotationProjection` 为 `package` 类型，保留 `package` 签名即可。
8. **`CaptureOverlayController.swift` 4 文件拆模跨区符号清单**：实测仅 13 个 `private` 符号跨文件（跨 4 文件 `CGContext` 绘图扩展、跨 3 文件 `OverlayPixelGrid`、跨 2 文件 11 个类型）+ coordinator↔canvas 63 处 `fileprivate` 须升为 `internal`；`OverlayCanvasView` 187 处 `private` 及 6 个局部类型保持 `private` 零泄漏；3 个新文件头净增约 `+15–20` 行。
9. **热路径与脚本门禁预检**：`BoxBlurEngine` 合并与 `VP8LLosslessEncoder` LZ77 去重须 `@inline(__always)`；`PNGFileValidation` / `PNGMemoryValidation` 不硬合状态机，仅抽公共 helper 守住 64 KB 流式峰值；`scripts/` 无硬编码文件名/符号，`test-release-policy.py` 基线已绿。

---

## 4. 实施后实测对照（Ticket 05 回填，`9d9c720 → 03ea2c5`）

以官方标尺 `python3 scripts/measure-baseline.py --baseline-ref 9d9c720` 与三道隔离门禁实测：

| 指标 | 基线（`9d9c720`） | 最终提交（`03ea2c5`） | 净变化 |
|---|---:|---:|---|
| `Sources/` 文件 / 物理行 / SLOC | `47` / `30,417` / `26,996` | `50` / `29,639` / `26,297` | `+3` 文件 / **`−778` 行（−2.56%）** / **`−699` SLOC（−2.59%）** |
| `Sources/AirSnipCore/` | `18` / `9,313` / `8,206` | `18` / `9,028` / `7,948` | `−285` 行 / `−258` SLOC |
| `Sources/AirSnipApp/` | `29` / `21,104` / `18,790` | `32` / `20,611` / `18,349` | `−493` 行 / `−441` SLOC |
| `Tests/` | `46` / `30,195` / `27,918` | `46` / `29,884` / `27,622` | `−311` 行 / `−296` SLOC（`620` 测试，20 skip） |
| Release `iSnip`（arm64 未签名 / 签名） | `8,609,208 B` / `8,559,312 B` | `8,408,856 B` / `8,360,144 B` | **`−200,352 B`（−2.33%）** / **`−199,168 B`（−2.33%）** |

- **巨石拆模结果**：`CaptureOverlayController.swift`（6,325 行）已删除，拆为 `CaptureSessionCoordinator.swift`（1,320 行）、`OverlayChromeEngine.swift`（1,841 行）、`LayeredOverlaySurface.swift`（244 行，10 层属性与 3 个 `CALayer` 子类全 `private`）、`OverlayCanvasView.swift`（2,894 行，189 处 `private` 零外泄）。
- **双轴 `code-review` 闭环（`03ea2c5`）**：修复 `PixelBufferRGBA(cgImage:)` 临时 `&buf` 指针逃逸 UB、撤回 4 处纯格式压行折叠（保证 0 压行高尔夫）、修复 `PinWindowController` 缩进、收回 2 处多余 `fileprivate → internal`、改用显式 `KeyPath` 映射替代跨 target 位置 `zip`、提取跨文件 `MagpieHoverPillButton`、并用 `NSLock` + PNG IHDR `colorType == 3` 强化现役双压缩测试。
- **三道隔离门禁与签名包**：`test-release-policy.py` ok；全量隔离 `swift test` **620 项 0 失败**（`AirSnipCoreTests` 145 + `AirSnipAppTests` 475，0 新增 skip）；深签名 `test-app-smoke.sh` `smoke-test: ok`（clipboard `34,839 → 14,475 B`，disk `34,839 → 11,561 B (-67%)`）；已产出双架构深度签名测试包 `v1.0.18-beta-6`（`arm64` + `amd64` `.dmg`/`.zip`/`.sha256`）。

## Related Pages

- [index.md](index.md)
- [first-principles-refactor-decisions.md](first-principles-refactor-decisions.md)
- [stage3-final-summary-2026-12-10.md](stage3-final-summary-2026-12-10.md)
- [ADR 0009](../adr/0009-zero-break-slimming-ceiling.md)
