# 首次 OCR 慢响应透明提示 · 设计规格

- **日期**：2026-12-30
- **分支 / 基线**：`refactor/remove-translation` @ `aceb9eb`（`v1.0.18`，build `44`）
- **执行清单**：[docs/ocr-cold-start-feedback/README.md](ocr-cold-start-feedback/README.md)
- **领域词典**：[GLOSSARY.md](../GLOSSARY.md) 保持零改动

---

## 1. 背景与实证根因

本机实测（macOS 27.2 Build `26A434`，Apple Silicon，`iSnip v1.0.18`）表明：

1. 全新安装、卸载重装或 macOS 系统升级后，首次触发离线文字识别会耗时约 **30–33 秒**（`16:59:45.025 → 17:00:18.160`）。
2. 根因并非 iSnip 卡死或异常重试，而是 `aned` / `ANECompilerService` 首次为 `io.zzusec.airsnip` 编译 Apple Vision 的 4 组 E5RT 模型并写入磁盘缓存（`~/Library/Caches/io.zzusec.airsnip/com.apple.e5rt.e5bundlecache/<Build>/`，共 332 KB），其中仅主识别网络 `main_1024`（55.6 KB）编译就占 **26.4 秒**。
3. 首次完成后，后续识别（含重启应用及覆盖升级）直接命中磁盘缓存，恢复亚秒级；iSnip 出于极低资源占用原则坚持**不做启动预热、不拉后台预编译子进程**（避免主进程常驻 ~50 MB Vision 堆、避免 `main_1024` 分桶未命中与新装即用时的 ANE 优先级反转）。
4. 痛点在于当前结果窗在整整 33 秒内仅显示「识别中…」，静默自动复制模式仅显示「正在识别 / 点击取消」，没有任何说明，极易让用户误以为卡死。

---

## 2. 目标设计与核心契约（已通过 Shift-left Pre-mortem 审校）

### 2.1 纯内存状态判定（零落盘、零私有路径耦合）

在 `Sources/AirSnipApp/OCRBubbleWindowController.swift` 的 `OCRBubbleManager` 中新增：

- `private var warmedLanguages: Set<String> = []`
- `@Published private(set) var isSlowWarmup: Bool = false`
- `var scheduleSlowWarmup: FeedbackScheduler = scheduleFeedback`（可注入时钟接缝，单测使用 `FeedbackTestClock` 瞬时推进，不真等 2.5 秒）。

**触发「首次初始化」提示的充要条件（同时满足）**：
1. 当前识别处于 `.healthy` 正常阶段且已等待超过 **2.5 秒**；
2. 当前 `profile.language` 不在 `warmedLanguages` 中；
3. 当前截图不是超大长图（`image.height <= 4000`），避免重启后首张即超长图时误报“首次初始化”。

**写入 `warmedLanguages` 的唯一时机**：
- 仅当识别成功返回且 **`result.hasText == true`** 时插入 `profile.language`。
- 被取消、报错、或仅返回「未识别到文字」（`result.hasText == false`，可能尚未执行主识别网络 `main_1024`）时均不标记。
- 重启应用后系统磁盘缓存已热，识别通常 < 1 秒完成，不会触发 2.5 秒阈值，因此无需写 `UserDefaults` 或 `config.json`，也不污染隔离单测；同时天然支持首次切换新语言（如 `ko-KR`）触发的模型编译提示。

### 2.2 两条展示路径的精确表现

#### A. 结果窗模式（`!(autoCopy && closeAfterCopy)`）

- **`0 ~ 2.5s`**：保持现有转圈 + `识别中…` / `Recognizing…`，常规识别零视觉变化。
- **`> 2.5s`（满足首次初始化条件且仍为 `.healthy`）**：
  - 主行：转圈 + `首次初始化离线识字引擎…` / `Initializing offline OCR…`
  - 副行（`.multilineTextAlignment(.center)`、`.fixedSize(horizontal: false, vertical: true)` + 水平边距，适配最小窗 `380×250` 不截断）：
    - 中文：`首次安装或系统更新后需初始化系统模型（约 20–30 秒），之后将秒速识别`
    - 英文：`First-time model setup after install or macOS updates takes ~20–30s. Future runs are instant.`
  - 下方提供轻量 `取消` / `Cancel` 按钮（调用 `dismiss()`，与 `.rescuing` 风格统一）。
- **`> 2.5s`（不满足首次条件，如已预热或 `image.height > 4000`）**：保持 `识别中…` / `Recognizing…`。

#### B. 静默自动复制模式（`autoCopy && closeAfterCopy`，即 `showFallbackPanel != nil`）

- **`0 ~ 1.0s`**：无任何 Toast。
- **`1.0 ~ 2.5s`**：弹出原 Toast，标题 `正在识别` / `Recognizing Text`，副标题 `点击取消` / `Click to cancel`（完整保持既有 `OCRCopyCloseTests` 契约）。
- **`> 2.5s`（满足首次初始化条件且仍为 `.healthy`）**：
  - **标题保持 `正在识别` / `Recognizing Text` 不变**；
  - **仅升级 `detail`**：`首次初始化离线识字引擎（约 20–30 秒）· 点击取消` / `First-time model setup (~20–30s) · Click to cancel`；
  - 同步更新 `self.recognitionProgressToast` 句柄并保留原 `onClick` 取消回调，避免残留僵尸 Toast。

### 2.3 生命周期与竞态保护

- **救援优先级**：`recognitionPhase` 进入 `.rescuing` 时，`stopRecognitionProgress()` 立即取消 2.5 秒计时句柄并重置 `isSlowWarmup = false`，由「正在恢复文字识别服务…」接管。
- **统一回收**：识别完成、失败、用户取消、关闭面板或发起新一轮识别时，`stopRecognitionProgress()` 统一取消进度任务与慢提示调度句柄，并重置 `isSlowWarmup = false`，零计时器泄漏。

---

## 3. 性能与资源约束

- **零后台开销**：0 新增子进程、0 启动预热、0 常驻内存增量、0 `UserDefaults` / `config.json` 写入。
- **零私有 API 依赖**：不访问任何 Apple 未公开缓存目录名或私有接口。
- **改动极小**：仅 1 个生产文件（`Sources/AirSnipApp/OCRBubbleWindowController.swift`，约 30–40 行）。

---

## 4. 验收标准（AC）与完成定义（DoD）

- **AC-1（双模式 2.5s 触发）**：首次 OCR 在 `2.5s` 前不显示初始化说明；`2.5s` 后结果窗展示中英文首次初始化主副文案（适配最小宽 `380pt` 不截断）及「取消」按钮，静默自动复制模式 Toast 保持标题 `正在识别 / Recognizing Text` 并升级 `detail` 且点击仍可立即取消且不残留 Toast。
- **AC-2（精确状态边界）**：
  - 返回 `hasText == true` 后，同语言再次超时不再显示首次初始化提示；
  - 首次仅返回空文本（`hasText == false`）、报错或被取消后，下一次仍会正常显示；
  - 切换到未预热新语言（如 `ko-KR`）且超 `2.5s` 时正常显示；
  - 超大长图（`image.height > 4000`）超 `2.5s` 时不误报“首次初始化”。
- **AC-3（竞态与零退化）**：进入 `.rescuing` 或取消/完成/切图后，`isSlowWarmup` 立即复位且计时器取消；既有 `OCRCopyCloseTests`、`OCRRecoveryTests` 与全量隔离测试、发布策略、打包冒烟全部 0 失败。
- **DoD**：2 张工单逐票 TDD 绿灯与原子提交、完成并行双轴代码复审（Standards + Spec）、通过隔离门禁并回填实测结果至本规格与工单状态。

---

## 5. 实证交付记录（2026-12-30）

- **提交链路**（锚点 `aceb9eb`）：
  - `bce5d62` — Ticket `01`：结果窗与静默自动复制双模式 2.5s 慢响应透明提示、纯内存按语言预热跟踪及可注入时钟 TDD 回归单测（OCR 套件 `37/37` 通过）。
  - `e8e4bb5` — Ticket `02` 双轴复审修复：补齐 `self.isSlowWarmup = true` 后同步重入 `guard current()` 守卫、非 `.healthy` 阶段（含 `.suspected`）立即复位 `isSlowWarmup`、提取局部 `showProgressToast(detail:)` 消除重复 Toast 构造，并补齐最小窗 `380×250`、`< 2.5s` 原始文案、静默模式 `.rescuing` 抢占与切图替换回归单测。
- **三道隔离门禁实证**：
  1. `python3 scripts/test-release-policy.py` → `release-policy: ok (iSnip v1.0.18, build 44)`
  2. 全量隔离 `swift test` → `AirSnipCoreTests` **145/0**（8 skipped）+ `AirSnipAppTests` **493/0**（12 skipped）= **638 executed / 0 failures**（零新增跳过）
  3. 隔离 `sh scripts/test-app-smoke.sh` → `PackagedSmokeTests` + 7/7 冒烟与贴图历史全绿 → `smoke-test: ok (iSnip v1.0.18)`
- **红线核验**：仅改动 `Sources/AirSnipApp/OCRBubbleWindowController.swift` 与 `Tests/AirSnipAppTests/OCRCopyCloseTests.swift`；零后台进程、零 `UserDefaults`/`config.json` 写入、零私有路径耦合；`GLOSSARY.md`、`Info.plist`、`Package.swift` 与 `/Applications/iSnip.app` 未改动。
