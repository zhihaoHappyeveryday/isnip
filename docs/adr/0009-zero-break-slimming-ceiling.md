# 0009：放弃无损删半目标，确立零破坏瘦身实证上限与巨石拆模边界

**状态：已实施并完成双轴复审、三道隔离门禁与 `v1.0.18-beta-6` 打包实证。** 2026-12-29 · 基线 `refactor/remove-translation@9d9c720` → 最终代码提交 `03ea2c5`（`Sources/` 47 → 50 文件 / `30,417 → 29,639` 物理行 / `26,996 → 26,297` SLOC，`Tests/` 46 文件 / `30,195 → 29,884` 物理行 / `27,918 → 27,622` SLOC）。完整保留 [ADR 0001](0001-store-closed-pins-on-disk.md)–[ADR 0008](0008-async-single-clipboard-publication.md) 确立的全部产品、性能、内存与恢复不变量。

## Context · 实测证明「删掉一半」与「什么都别弄坏」数学不可兼得

在 2026-12-10 首轮第一性原理瘦身（Stage 0 → 3，净减 11.6%）以及随后合入 v1.0.17 OCR 故障救援（[ADR 0006](0006-lazy-ocr-rescue-worker.md)）、移除内置翻译（[ADR 0007](0007-remove-translation.md)）、v1.0.18 内存/流畅度优化（[ADR 0008](0008-async-single-clipboard-publication.md)）、长截图预览高清化、标注选区边界约束与光标同步之后，我们针对“能否在不弄坏任何现有能力的前提下删掉一半代码库”对全仓 47 个源码文件做了逐行实证审计（完整行账本见 [2026-12-29 全仓三层减码实测](../wiki/zero-break-slimming-audit-2026-12-29.md)）：

| 实测维度 | 基准事实（`9d9c720`） | 对决策的影响 |
|---|---|---|
| 代码密度与历史参照 | `Sources/` 仅含 9.2% 空行、2.0% 注释；上游原版 `zzusec/isnip` v0.3.19（剔除翻译与 `SmokeTestRunner`）本身已有 `17,447` 行 | 仓库已无大块注释或复制粘贴水分；即便退回原版也高于 50% 目标线（`≤ 15,208` 行）。 |
| Tier 1（零测改纯去重）+ 生产无用死代码/空转探针 | 纯零测试改动清理上限仅 `~680–970` 行（`2.2%–3.2%`）；加上经逐行实证对生产零作用的死接口与 `2bd77c5` 回退遗留空转 `LongshotROI` 探针，总净减上限仍仅 **`~970–1,195` 行（`~3.2%–3.9%`）** | 严格不破坏既有功能、防线、像素级 UI 与零外部依赖时，真实可删空间在 4% 以内。 |
| Tier 2（放宽防线/性能/手绘 UI） | 卸掉 OCR 进程外救援（~1,320L）、贴图历史加固（~660L）、冷存（~485L）、TOCTOU/zlib 校验（~580L）、异步剪贴板（~265L）、自定义手绘与 Magpie UI / 5 层合成 / 光栅缓存（~1,500–2,400L）等全部防线与优化，累计也仅 `25%–30%`（`~7,600–9,000` 行） | 即便牺牲过去多轮打磨的稳定性与流畅度防线，距离 50% 仍差 `6,000–7,600` 行。 |
| Tier 3（砍整块产品功能） | 跨过 50%（净删 `≥ 15,209` 行）唯一数学路径是在 Tier 2 之上继续砍掉长截图（~5,020L）、贴图磁盘历史（~1,275L）、离线 OCR 或内置压缩等整块功能 | 必须重新定义产品范围，与“什么都别弄坏”直接冲突。 |

## Decision · 坚守 L1–L4 与零依赖，只做实证零破坏瘦身与唯一巨石拆模

1. **永久确立实证零破坏上限，放弃拍脑袋 50% 指标**：考核分母严格限定为 [scripts/measure-baseline.py](../../scripts/measure-baseline.py) 统计的 `Sources/` 物理行与 SLOC，禁止靠删有效测试、压行高尔夫、跨 target 搬运或引入第三方 SwiftPM 依赖制造虚假减码。
2. **清理全部经逐行实证“生产零作用”的代码并重建对应测试**：允许删除生产 0 调用或运行时纯空转废帧的代码（`LongshotStitcher.rowHash`/`rowHashes`、同步旧压缩 API `PngSmartCompressor.compress`/`optimizeWithOxipng`/`encodePNGWithReport`/`PngCompressionResult` 与 `ImageEncoder.encode` 死参数、`2bd77c5` 回退遗留的空转 `LongshotROI`/`LongshotROIStream`/`probeScrollMovement`、测试专用 `ClosedPinHistory.remember` 重载、以及并入 `PixelBufferRGBA` 不透明快路径后的 `LongshotCaptureSource.raster`），并按需重写测试覆盖现役生产链路（如双链路 `clipboardPNG` + `PNGFileDelivery`、`LongshotCrop` 80 组随机几何与 `PixelBufferRGBA` 像素等价性），其余 617+ 既有测试保持一字不动。
3. **只拆 `CaptureOverlayController.swift`（6,325 行）为 4 个顶层职责文件**：按 `CaptureSessionCoordinator.swift`、`OverlayChromeEngine.swift`、`LayeredOverlaySurface.swift`、`OverlayCanvasView.swift` 拆分，保持 `OverlayCanvasView` 内部 187 处 `private` 及局部辅助类型封装零外泄；其余 7 个 1,355–2,283 行文件保持原地不动，避免无收益的 `git blame` 扰动。
4. **保持零第三方依赖与 `GLOSSARY.md` 洁净**：不引入 `libwebp` 等外部包替代纯 Swift 自研编解码；本轮不改任何用户功能或领域概念，[GLOSSARY.md](../../GLOSSARY.md) 保持零改动。

## Considered Options · 为什么否决其余路径

- **为凑 50% 强砍整块产品功能（Tier 3）**：需要砍掉页面长截图（~5,020L）等核心差异化能力，背离“什么都别弄坏”的初衷；未来若真要收缩产品定位，应单独发起产品裁撤决策（类比 [ADR 0007](0007-remove-translation.md)），而非包装成“无损瘦身”。
- **卸掉重型防线与手绘自定义 UI（Tier 2）**：最高也仅省 25%–30%，却会回退 OCR 崩溃救援、隐藏贴图 50× 内存下降、剪贴板免卡顿退场、PNG 损坏校验、TOCTOU 安全保存与 120Hz 5K 交互等已被真机实证过的核心体验。
- **把 `Tests/`（30,195 行）混入分母或引入外部 C 库替代纯 Swift 算法**：前者会诱导删测试凑数，后者只是把维护与分发复杂度转嫁给外部构建链，均非第一性原理减复杂度。
- **把全仓所有 >1,800 行文件连同 `OverlayCanvasView` 内部一起细拆**：净减 0 行却会迫使 `OverlayCanvasView` 约 80–120 处 `private` 状态外泄为模块级 `internal`，并大面积污染其他核心文件的 `git blame`。

## Consequences · 影响边界与实测回填位

- **正向结果**：确立清晰的工程底线，防止未来再次在零破坏前提下投入无效的“减半重构”尝试；消除 `2bd77c5` 回退后长截图每步多余的 `SCStream` 与丢弃帧抓屏开销；将冒烟与单测从测试已退役同步压缩接口升级为验证现役 `clipboardPNG` + `PNGFileDelivery` 双链路；拆开全仓唯一 6,325 行巨石文件同时零破坏 `OverlayCanvasView` 内部封装。
- **已知取舍**：本轮净减码幅度诚实收敛在约 `3.2%–3.9%`（`~970–1,195` 物理行），无法靠纯重构把 iSnip 压到 15,000 行；若未来确实需要 >10% 级代码瘦身，必须先做显式产品/防线取舍。

### 实施后实测回填（Ticket 05 完成，最终代码提交 `03ea2c5`，`v1.0.18-beta-6`）

| 归因维度 | 改前基线（`9d9c720`） | 改后最终提交（`03ea2c5`） | 实测变化（Delta） |
|---|---:|---:|---|
| `Sources/` 文件数 / 物理行 / SLOC（`measure-baseline.py`） | `47` / `30,417` / `26,996` | `50` / `29,639` / `26,297` | `+3` 文件 / **`−778` 行（−2.56%）** / **`−699` SLOC（−2.59%）**（零压行高尔夫） |
| `Sources/AirSnipCore/` 物理行 / SLOC | `9,313` / `8,206` | `9,028` / `7,948` | `−285` 行 / `−258` SLOC |
| `Sources/AirSnipApp/` 物理行 / SLOC | `21,104` / `18,790` | `20,611` / `18,349` | `−493` 行 / `−441` SLOC（含拆 4 文件 + `LayeredOverlaySurface` 深封装） |
| 巨石单文件 `CaptureOverlayController.swift` | `6,325` 行 / `5,603` SLOC | 已移除，拆为 4 文件（`1,320` / `1,841` / `244` / `2,894`） | 消灭全仓唯一 >6,000 行巨石；`OverlayCanvasView` 189 处 `private` 零外泄 |
| `Tests/` 文件数 / 物理行 / SLOC | `46` / `30,195` / `27,918` | `46` / `29,884` / `27,622` | `−311` 行 / `−296` SLOC（`620` 测试，20 skip，0 新增 skip） |
| Release 主二进制字节数（`iSnip`, arm64，未签名同工具链） | `8,609,208 B` | `8,408,856 B` | **`−200,352 B`（−195.7 KiB / −2.33%）** |
| Release 主二进制字节数（`dist/iSnip.app`, arm64，已签名） | `8,559,312 B`（`v1.0.18-beta-5`） | `8,360,144 B`（`v1.0.18-beta-6`） | **`−199,168 B`（−194.5 KiB / −2.33%）** |
| 隔离全量 `swift test` | 基线无退化 | `AirSnipCoreTests` `145`（8 skip）+ `AirSnipAppTests` `475`（12 skip）= **`620` 项，0 失败** | 全绿，0 新增 skip |
| 发布策略门禁（`scripts/test-release-policy.py`） | `ok (iSnip v1.0.17, build 43)` | `release-policy: ok (iSnip v1.0.17, build 43)` | 全绿（`Info.plist`/`CHANGELOG.md` 零改动） |
| 打包冒烟门禁（`scripts/test-app-smoke.sh`） | 待填 | `codesign --verify --deep --strict` + `smoke-test: ok (iSnip v1.0.17)` | 现役双 PNG 实测：clipboard `34,839 → 14,475 B`；disk `34,839 → 11,561 B (-67%)`（IHDR color type=3 + `pngquant`/`oxipng` + 144 DPI） |

> 注：经 Ticket 05 双轴复审主动撤回 ~61 行纯格式折叠（严守零压行高尔夫）并为 `LayeredOverlaySurface` 补齐 10 个 `CALayer` 私有封装接口（+35 行）后，最终 `Sources/` 诚实净减 **−778 物理行 / −699 SLOC**，进一步印证了本 ADR 关于“严格零破坏上限在 3%–4% 以内”的实证结论。

[设计规格](../zero-break-slimming-spec.md) · [执行清单](../zero-break-slimming/README.md) · [全仓三层实测账本](../wiki/zero-break-slimming-audit-2026-12-29.md)
