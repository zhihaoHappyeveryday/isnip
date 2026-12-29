# 零破坏代码瘦身与巨石拆模设计规格（Zero-Break Slimming & Overlay Split）

**状态**：设计基线与逐票清单已落盘（待实施 `01 → 05`）
**目标分支**：`refactor/remove-translation`（基于 `9d9c720`）
**关联文档**：[ADR 0009](adr/0009-zero-break-slimming-ceiling.md) · [执行清单](zero-break-slimming/README.md) · [2026-12-29 全仓实测账本](wiki/zero-break-slimming-audit-2026-12-29.md)

---

## 1. 背景与实证结论

全仓 `Sources/` 基线（由 [scripts/measure-baseline.py](../scripts/measure-baseline.py) 实测于 `9d9c720`）为 **47 文件 / 30,417 物理行 / 26,996 SLOC**（空行 9.2%，注释 2.0%）；`Tests/` 为 **46 文件 / 30,195 物理行 / 27,918 SLOC**（627 个测试）。

经 `/grill-with-docs`（`Q1`–`Q12`）与 Shift-Left 逐行预检，已实证以下边界：
- 在守住 **L1 核心功能 + L2 全部 ADR 0001–0008 与性能/内存防线 + L3 像素级自定义 UI + 零第三方 SwiftPM 依赖**的前提下，无法在不破坏产品能力的情况下删掉 50% 代码（即便原版上游 v0.3.19 去翻译后也有 17,447 行；全部 Tier 2 放宽防线与手绘 UI 也仅到 25%–30%）。
- 真正零破坏可落地的收益集中在两件事：
  1. **实打实清理生产无用代码、空转废弃链路与纯去重**（预计净减 `~970–1,195` 物理行 / `~3.2%–3.9%`），并顺带消除 `2bd77c5` 回退后长截图每步多余的 `SCStream` 空转截屏；
  2. **按 4 个顶层职责拆开全仓唯一的 6,325 行巨石文件 `CaptureOverlayController.swift`**，在不泄漏 `OverlayCanvasView` 内部 187 处 `private` 封装的前提下显著降低阅读与维护成本。

---

## 2. 已锁定的设计决策（`Q1`–`Q12` + Shift-Left 9 项排雷）

1. **考核分母与反作弊**：仅以 `scripts/measure-baseline.py` 的 `Sources/` 物理行与 SLOC 净变化为准；严禁压行高尔夫、靠删有效测试凑数、跨 target 搬运或引入第三方 SwiftPM 依赖。
2. **清理全部已实证生产无用代码并重建现役测试**：
   - 删 `LongshotStitcher.rowHash` / `rowHashes`（45L，0 生产调用），退 1 处旧单测。
   - 删同步旧压缩 API（`PngSmartCompressor.compress` / `optimizeWithOxipng` / `formatByteCount`、`ImageEncoder.encodePNGWithReport`、`PngCompressionResult`、`ImageEncoder.encode` 上的死参数 `smartPngCompression` / `pngQuality` / `oxipngMax` 及 24L 死摘要，~155L，0 生产调用）；将 `AirSnipCoreTests`（原 L1150、L1865）与 `SmokeTestRunner`（原 L79、L2174）重建为覆盖现役双链路 `PngSmartCompressor.clipboardPNG` + `PNGFileDelivery.save(..., optimize: true)`，并通过注入 `helper:` 计数确认 **`pngquant` 与 `oxipng` 双工具均被真实调用**、体积缩小且保持 144 DPI 与窗口透明圆角。
   - 删 `2bd77c5` 回退遗留空转链路 `LongshotROI` / `LongshotROIStream` / `LongshotScrollChanges` / `probeScroll` / `probeScrollMovement` / `scrollChanges` / `observeScrollChanges`（~250L）；在 `LongshotLifecycleTests` 中**保留** `testRandomROIConfigurationMatchesPointAndPixelGrids` 前半段全部 80 组随机 `LongshotCrop` 几何校验（更名为 `testRandomCropGeometryMatchesPointAndPixelGrids`），仅删后半段 ROI 断言与 5 个纯 ROI 测试（其中 2 个本为 opt-in skip）。
   - 删测试专用 `ClosedPinHistory.remember(_ snapshots:)` 与 `remember(_ snapshot:)`（7L，生产仅调 `remember(_ transfer:)`），在 `Tests/AirSnipAppTests/ClosedPinHistoryTests.swift` 以 6 行扩展无损承接 14 处调用。
   - 删 `LongshotCaptureSource.raster(_:)`（25L），由 `PixelBufferRGBA(cgImage:)` 吸收不透明 `alphaInfo` 快路径（+3L，逐字节等价且全仓提速），将 `IrregularLongshotTests.swift:153, 270` 切为直测 `PixelBufferRGBA(cgImage:)`。
3. **热路径精度与编译器安全护栏**：
   - `BoxBlurEngine` 合并纵横 pass 必须 `@inline(__always)`，保持 `BlurResourceTests` 1…96 全半径 `0/255` 逐通道一致与计时零退化。
   - `PNGFileValidation` / `PNGMemoryValidation` 不强行硬合两套不同语义的状态机，仅提取无分歧公共 helper，守住 64 KB 流式 ~1 MiB 峰值与零拷贝 `Data` 扫描。
   - `VP8LLosslessEncoder` LZ77 合并循环必须 `@inline(__always)` 并合并 RIFF 头逻辑，2× Retina WebP 往返 100% 逐像素一致。
   - `AnnotationRenderer.drawSelectionGizmos`（2 参 `public`）、`AnnotationModel.hitTestBody` / `hitTopmostObject`（2 参 `public`）直接删除 0 调用 `public` 转发外壳、保留 `package` 签名（避免 `package` 参数暴露在 `public` 默认参数中）。
   - `MagpieDesignSystem.swift` 保留 5 个含 `private` `@Environment`/`@State` 存储属性结构体的显式 `init`（防止 Swift 合成 `private` memberwise init 编译失败），仅删 `.secondary`/`.warning`（同步去默认参数）、`MagpieCopyButton.customHelpText`/`helpText:`、`MagpiePalette.init(isDark:)` 并合并 `MagpieSettingRow` 双 init。
   - `ToastHUD.color(_:)` 改用 `RGBAColor(hex: UInt32).nsColor`（sRGB 逐字节等价）。
4. **`CaptureOverlayController.swift` 4 文件拆模蓝图**：
   - 拆为：`CaptureSessionCoordinator.swift`、`OverlayChromeEngine.swift`、`LayeredOverlaySurface.swift`、`OverlayCanvasView.swift`；其余 7 个 1,355–2,283 行文件保持原地不动。
   - 跨文件访问收口：仅将预检确认的 **13 个跨文件 `private` 符号**（跨 4 文件 `CGContext` 绘图扩展、跨 3 文件 `OverlayPixelGrid`、跨 2 文件 `DirectionalResizeCursor`/`OverlayPresentation`/`AnnotationImage`/`PinAnnotationEntry`/`OverlayCanvasSource`/`ToolDescriptor`/`WheelParameter`/`AnnotationKind.toolbarTool`/`CanvasDamage`/`OverlayMask`/`LayeredOverlaySurface`/`OverlaySnapshotView`）与 coordinator↔canvas **63 处 `fileprivate`** 升为清晰 `internal` 契约；`OverlayCanvasView` 内部 **187 处 `private`** 与局部类型（`OverlayPanel`、`LoupeGridRaster`、`OverlayLayer`/`OverlayShapeLayer`/`OverlayPaintLayer`、`ASRect.clampedToBounds`）保持 `private` 零外泄。
5. **文档、分支与隔离红线**：
   - [GLOSSARY.md](../GLOSSARY.md) 零改动；`Info.plist`、`CHANGELOG.md`、`/Applications/iSnip.app` 零改动；零干扰本机运行中的生产实例；不执行 `git push`；直接在 `refactor/remove-translation` 按逐票绿灯原子提交。

---

## 3. 验收标准（AC）与完成定义（DoD）

### AC（验收标准）
- **AC-1**：`Sources/` 静态扫描零残留上述全部已实证生产无用代码与空转 `LongshotROI` 链路；长截图自动滚动不再拉起 `SCStream` 或执行丢弃式探测帧。
- **AC-2**：`LongshotLifecycleTests` 保留 80 组随机 `LongshotCrop` 校验；`AirSnipCoreTests` 与 `SmokeTestRunner` 升级覆盖现役 `clipboardPNG` + `PNGFileDelivery`（实证双工具 `pngquant` + `oxipng` 均运行、体积缩小、144 DPI、窗口圆角透明）；`ClosedPinHistoryTests` 与 `IrregularLongshotTests` 无损承接；其余 617+ 既有测试一字不动全绿。
- **AC-3**：`AirSnipCore` 去重保持 `BoxBlurEngine` 1…96 全半径 `0/255` 一致、`PNGFileValidation` 流式峰值与校验零退化、`PixelBufferRGBA` 逐字节等价、`VP8LLosslessEncoder` 无损往返一致，并清理确认 0 调用死符号。
- **AC-4**：`AirSnipApp` 去重保持自定义像素 UI、AX 可访问性树、快捷键与 ADR 0001–0008 零退化；`MagpieDesignSystem` 编译通过且仅删确认死项；`ToastHUD` sRGB 逐字节等价。
- **AC-5**：`CaptureOverlayController.swift` 拆为 4 个顶层职责文件并删除原巨石；`OverlayCanvasView` 187 处 `private` 与 6 个局部类型零外泄，仅预检清单内符号升为 `internal`。
- **AC-6**：以 `scripts/measure-baseline.py` 统计 `Sources/` 净变化（预期净减 ~970–1,195 物理行 / ~3.2%–3.9%），零压行作弊、零第三方依赖。
- **AC-7**：`GLOSSARY.md` 零改动；`ADR 0009`、`docs/wiki/` 与本规格在收口时回填 `9d9c720` vs 最终提交实测数据。
- **AC-8**：不触碰 `Info.plist` 版本号、`CHANGELOG.md`、`/Applications/iSnip.app` 与远端仓库，零干扰本机运行中实例。

### DoD（完成定义）
- **DoD-1**：在 `refactor/remove-translation` 按依赖拓扑完成 `00 → 01/03 → 02/04 → 05` 逐票绿灯原子提交并勾选工单。
- **DoD-2**：在独立临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` / `ISNIP_OUT_APP` 下三道门禁全绿：`swift test`（0 失败，无新增跳过）、`python3 scripts/test-release-policy.py`、`sh scripts/test-app-smoke.sh`（严格深签名 + 现役双压缩链路实测）。
- **DoD-3**：完成 Standards + Spec 双轴 `code-review` 并关闭全部阻塞项。
- **DoD-4**：用 `scripts/measure-baseline.py` 回填 `9d9c720` vs 最终提交的精确行数、SLOC、Release 主二进制字节数与门禁结果至 [ADR 0009](adr/0009-zero-break-slimming-ceiling.md) 与 [2026-12-29 实测账本](wiki/zero-break-slimming-audit-2026-12-29.md)。
- **DoD-5**：最终工作区洁净（`git status` 仅保留原有未跟踪 `.scratch/`），零临时产物污染 `dist/` 或仓库。

---

## 4. 实证验收记录（Ticket 05 回填）

*(待 `01 → 05` 全部完成后回填。)*
