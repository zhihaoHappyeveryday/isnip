# 0007：彻底移除内置划词翻译与截图翻译

**决策：从 `refactor/remove-translation` 分支彻底移除全部内置翻译能力（已实施并完成全门禁实测复核）。** 2026-12-25 · 基线 `42902c8`（iSnip 1.0.17 / Build 43）。不改变 [ADR 0001](0001-store-closed-pins-on-disk.md)–[ADR 0006](0006-lazy-ocr-rescue-worker.md) 确立的任何核心不变量。

## Context · 产品收敛优先于微弱内存收益

iSnip 在先前版本基于 macOS 15+ 系统 `Translation` 框架、`NaturalLanguage` 与辅助功能公开选区 API 集成了划词翻译（`⌥D` 与可选悬浮按钮）、截图翻译（`⌥S`）及文字识别窗内翻译。新版本明确不再使用内置翻译能力，希望将产品收敛为纯粹的截图、标注、贴图、页面长截图与离线文字识别工具。

决策前对本机运行中的生产实例（v1.0.17 Build 43）实测如下：

| 观测维度 | 改前基线实测（`42902c8` / 运行中实例） | 对决策的影响 |
|---|---|---|
| 翻译相关系统库内存 | 总 `phys_footprint` `128 MB`（峰值 `647.3 MB`），`Translation` / `_Translation_SwiftUI` / `NaturalLanguage` 等 Dirty + Swapped 合计 `< 50 KB`（`< 0.04%`） | 移除翻译不是内存大头优化；价值在于收敛产品范围、减维护面、断框架链接与释放全局热键。 |
| 主二进制符号占比 | `8.4 MB` 二进制中翻译相关符号 `566 / 29,835`（约 `1.9%`），链接 `Translation`、`_Translation_SwiftUI`、`NaturalLanguage`、`libswiftNaturalLanguage` | 彻底移除才能干净断掉全部 4 个系统动态库链接与 macOS 15 版本门控。 |
| 辅助功能权限归属 | 页面长截图的自动平滑滚轮仍强依赖辅助功能权限与重置流程 | 删掉划词翻译后**不能**移除辅助功能权限检测、授权引导与重置入口，仅收窄说明文案。 |
| 测试与发布稳定性 | `PackagedSmokeTests/testTranslation` 依赖本机系统语言包与系统翻译服务，历史上多次出现超时干扰 | 移除翻译同时甩掉这条外部环境敏感的冒烟链路，但须保住附着在翻译测试里的非翻译回归覆盖。 |

## Decision · 彻底移除，零迁移兼容，不留死护栏

1. **全量移除所有翻译入口与依赖**：删除划词翻译（全局鼠标/滚轮监听、悬浮按钮、AX 选区读取、菜单栏与热键触发）、截图翻译（菜单栏、热键与识别后自动翻译）以及文字识别结果窗的译文分栏、语言选择、「翻译」按钮与 `⌘Enter` 重译；完全断开 `Translation` 与 `NaturalLanguage` 框架引用及全部 macOS 15 翻译版本门控。
2. **保留辅助功能权限链路**：通用设置中的辅助功能权限检测、授权引导与权限重置完整保留，文案收窄为「仅用于页面长截图自动平滑滚轮」。
3. **配置与热键采用零迁移向前兼容**：从配置与热键结构中直接删除 `translation`、`translateSelection`、`translateCapture` 及对应配置类型，依赖标准解码自动忽略旧版 `config.json` 里的残留键；不写一次性启动覆写迁移逻辑，并补齐旧版 JSON 无损解码回归测试。
4. **同步移除无现役调用方的只读 `⌘Z` 拦截**：文字识别结果窗收敛为单栏可编辑文本区后已不存在只读 `NSTextView`，一并移除面板中专防只读译文框撤销穿透的两行拦截与对应单测，遵循仓库“避免过度防御”的工程约定。
5. **在独立分支推进并保住全部非翻译测试护栏**：基于 `42902c8` 在独立分支 `refactor/remove-translation` 实施；4 处借用翻译夹具的非翻译回归测试改用普通 OCR 夹具，2 处藏在翻译测试里的唯一核心覆盖（多屏边界钳制 `panelFrame`、全局热键 `registerBindings`）迁移为常驻单元测试。

## Considered Options · 为什么不选其余路径

- **保留代码，仅改为默认关闭开关并默认解绑 `⌥D`/`⌥S`**：能消除热键占用与菜单栏打扰且完全可逆，但无法减少约 800–950 行维护源码、无法断掉 4 个系统框架链接与 macOS 15 门控，也保留了 OCR 结果窗双栏复杂度。既然新版本明确不用翻译，半保留不如彻底收口。
- **仅移除划词翻译，保留截图翻译与 OCR 窗内翻译**：只去掉全局鼠标监听，但仍需保留 `Translation` / `NaturalLanguage` 链接、双栏译文 UI、语言包报错分支与翻译冒烟测试，减负不彻底。
- **启动时主动迁移并覆写老用户 `config.json`**：会新增一次性迁移代码并在升级首次启动时主动写盘，违背仓库前期清理历史迁移逻辑的极简方向；自然忽略旧键在单向升级场景零风险。
- **直接提交在 `refactor/first-principles-slim-perf` 分支**：该分支当前与 `main` 对齐且定位为“零体验降级的性能瘦身重构”，将“移除功能”混入其中会污染主线语义并增加对照/回退成本。

## Consequences · 成本、边界与后续复核

- **正向结果**：释放 `⌥D`/`⌥S` 全局快捷键；主程序不再链接 4 个系统翻译/自然语言动态库；OCR 结果窗与设置页结构显著简化；去掉受系统语言包影响的翻译打包冒烟；所有非翻译功能（含页面长截图辅助功能权限与 v1.0.17 OCR 故障救援）保持零退化。
- **已知取舍**：若老用户曾为避开冲突显式解绑 `⌥D`/`⌥S`，升级并修改其他设置触发配置写盘后再**降级回退**到 v1.0.17，旧版会因缺键重新默认绑定这两个热键；另若未来需在纯 OCR 窗中新增只读可选文本区，须重新评估只读焦点上的 `⌘Z` 穿透保护。
- **实测对比口径**：由于翻译框架在进程内仅占 `< 50 KB`，远小于 macOS 单次冷启动 `phys_footprint` 的自然波动（±0.5–2 MiB），实施后验收以**精确归因指标**（`otool -L` 动态库列表、发布二进制字节数、符号数、源码/测试行数、`vmmap` 动态库脏页与全量门禁结果）为准，避免把系统噪音当作有效收益。

## 实施后实测复核

以下对照均在同一台 Apple Silicon（`arm64`）开发机、相同 `sh scripts/build-app.sh` Release 构建（ad-hoc 签名）及相同隔离临时探针口径（修改 `CFBundleIdentifier` + 隔离 `HOME`/`CFFIXED_USER_HOME`/`TMPDIR` + 关闭自动更新检查 + 全部全局热键解绑 + 启动静置 5 秒）下实测：

| 归因维度 | 改前基线（`42902c8` / `c516905`） | 改后产物（`refactor/remove-translation`） | 实测变化（Delta） |
|---|---:|---:|---|
| Release 主二进制字节数（`iSnip`） | `8,846,208 B` (`8.44 MiB`) | `8,409,840 B` (`8.02 MiB`) | **`-436,368 B` (`-426.1 KiB`, `-4.93%`)** |
| 直接链接动态库总数（`otool -L`） | `52` | `48` | **`-4`（4 个翻译/自然语言库全断）** |
| 目标 4 个框架直接链接 | `NaturalLanguage`, `Translation`(weak), `_Translation_SwiftUI`(weak), `libswiftNaturalLanguage`(weak) | **0** | **100% 断链** |
| 主二进制符号总数（`nm -m`） | `29,835` | `28,826` | **`-1,009` (`-3.38%`)** |
| 翻译/自然语言业务及框架符号（排除 `_CGAffineTransformMakeTranslation`） | `456` | **`0`** | **100% 清零** |
| `Sources/` 源码规模 | `48` 文件 / `30,004` 行 | `47` 文件 / `29,082` 行 | **`-1` 文件 / `-922` 行 (`-3.07%`)** |
| `Tests/` 测试规模 | `47` 文件 / `28,561` 行 | `46` 文件 / `28,026` 行 | **`-1` 文件 / `-535` 行 (`-1.87%`)** |
| 隔离进程 5 秒 `vmmap`（目标框架） | 映射 `_Translation_SwiftUI`、`TranslationAPISupport`、`Translation`、`TranslationUIServices`、`NaturalLanguage`、`libswiftNaturalLanguage`（空闲 Dirty/Swapped 均为 `0K`） | `_Translation_SwiftUI` 与 `TranslationAPISupport` **彻底消失**；其余由 macOS AppKit/SwiftUI 共享缓存间接映射（空闲 Dirty/Swapped 均为 `0K`） | 主动拉起的 SwiftUI 翻译桥接与支持库消失；印证内存不是大头（`phys_footprint` `14.4M → 13.9M`，属冷启动正常波动） |
| 隔离全量 `swift test` | `464` 执行，`14` 跳过，`0` 失败（`416.25s` XCTest / `513.64s` 总计） | `455` 执行，`13` 跳过，`0` 失败（`414.37s` XCTest / `512.68s` 总计） | **`0` 失败**（净减 9 条纯翻译单测与 1 条 `PackagedSmokeTests/testTranslation`） |
| 发布策略门禁（`scripts/test-release-policy.py`） | `ok (iSnip v1.0.17, build 43)` | `ok (iSnip v1.0.17, build 43)` | **通过** |
| 打包冒烟门禁（`scripts/test-app-smoke.sh`） | 含易受语言包波动影响的 `testTranslation` | `smoke-test: ok (iSnip v1.0.17)`（严格签名 + `pngquant`/`oxipng` + 端到端冒烟） | **通过（零语言包依赖）** |

> 边界核验：全过程本机生产实例 `/Applications/iSnip.app`（`PID 1005`）零干扰；`Info.plist`、`CHANGELOG.md`、`GLOSSARY.md` 与 `/Applications/iSnip.app` 保持未改动。

[设计规格](../remove-translation-spec.md) · [执行清单](../remove-translation/README.md)
