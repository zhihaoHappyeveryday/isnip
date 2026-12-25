# 移除翻译功能 · 执行清单与依赖

**状态：全部 4 张 Ticket 已实施并通过全门禁验收。** 分支：`refactor/remove-translation` · 基线：`42902c8`（iSnip 1.0.17 / Build 43）。[设计规格](../remove-translation-spec.md) · [ADR 0007](../adr/0007-remove-translation.md)

## 交付规则

- **每票绿灯**：按「先清上层消费者 → 再收缩底层契约 → 最后文档与全量验收」的顺序推进，每完成一张 Ticket 均须全仓编译通过且相关测试全绿。
- **零破坏保底**：截图、独立窗体截图、标注、贴图与已关闭贴图历史恢复、页面长截图（含辅助功能权限检测/授权/重置）、离线 OCR、二维码识别与 v1.0.17 故障救援链路不得出现任何回归。
- **零覆盖流失**：4 处借用翻译夹具的非翻译回归测试改用普通 OCR 夹具保留；2 处藏在翻译测试中的唯一核心覆盖（结果窗多屏负坐标钳制、全局热键注册与冲突）迁出成为常驻单元测试。
- **隔离实测**：全量单测、打包冒烟与基线对比均在隔离临时环境下运行，不干扰本机正在运行的 `/Applications/iSnip.app`，不修改版本号与 `CHANGELOG.md`，不覆盖 `/Applications/iSnip.app`，不推送远端。

## 依赖拓扑与可演示结果

本任务属于跨模块契约收缩（先剥离调用方，再收缩配置与热键定义），采用线性依赖链 `01 → 02 → 03 → 04`；开始 `01` 代码改动前先基于未修改的 `42902c8` 固化改前基线指标供 `04` 对照。

| 编号 / Ticket | 前置 | 可验证的用户结果 |
|---|---|---|
| [01 移除划词翻译与全局鼠标监听](issues/01-remove-selection-translation.md) | 无 | 菜单栏与全局热键不再响应划词翻译，设置页去掉划词悬浮按钮开关并收窄辅助功能说明；长截图自动滚轮与辅助功能权限链路不受影响，借用划词的 2 处非翻译回归测试改用普通 OCR 夹具保持通过。 |
| [02 移除截图翻译、OCR 窗内译文分栏与系统翻译框架链接](issues/02-remove-ocr-translation-and-frameworks.md) | 01 | 菜单栏与热键不再触发截图翻译，OCR 结果窗回归单栏可编辑文本窗，主程序完全断掉 `Translation` 与 `NaturalLanguage` 框架链接；其余 3 处借用翻译夹具的回归测试与多屏 `panelFrame` 断言完整保底，打包冒烟去掉易波动的翻译专项用例后全绿。 |
| [03 收缩配置、热键槽位与设置页分类](issues/03-contract-config-hotkeys-and-settings.md) | 02 | 全局热键释放 `⌥D` / `⌥S`，配置模型去掉翻译结构体与两翻译热键槽位，设置侧栏更名为「文字识别 / OCR」并清理搜索词；老版含翻译字段的配置文件可无损解码，保留热键的键盘/鼠标注册与冲突单测补齐通过。 |
| [04 清理用户文档、采集改后对照数据与全门禁验收](issues/04-docs-empirical-diff-and-verification.md) | 03 | 中英文 README 清理翻译描述与快捷键；隔离跑通全量单元测试、发布策略校验与打包冒烟；用精确归因指标完成改前 vs 改后实测对照并回填 ADR 0007。 |

## 验收标准（AC）

- **AC-1 入口与界面清空**：菜单栏无「划词翻译」「截图翻译」；全局热键释放 `⌥D` / `⌥S`；设置页移除「翻译目标语言」「划词后显示翻译按钮」「快捷翻译入口」与翻译快捷键；侧栏更名为「文字识别 / OCR」，搜索词与空态示例不含「翻译」。
- **AC-2 OCR 窗单栏收敛**：结果窗固定默认 `480×350`、最小 `380×250`、标题「文字识别 / Text Recognition」；无译文分栏、语言下拉、「翻译/重新翻译」按钮、`⌘Enter` 重译、主输入框旧 `.help` 悬停提示及只读 `⌘Z` 拦截。
- **AC-3 监听与框架断链**：移除划词全局鼠标/按键/滚轮监听与 `menuWillOpen`；发布版主二进制 `otool -L` 不再包含 `Translation`、`_Translation_SwiftUI`、`NaturalLanguage`、`libswiftNaturalLanguage`，符号表无翻译控制器/选区读取/翻译请求残留。
- **AC-4 离线 OCR 完好**：`⌃F`、截图内 `T`、贴图按 `T`、长截图识字、剪贴板识字、文件识字均正常；结果窗保留可编辑文本、`⇧⌘C` 全文复制、局部 `⌘C` 复制、逐行/合并换行、语言切换、二维码卡片、置顶、`Esc` 关闭、自动复制、复制后关闭识别框，以及 v1.0.17 的按需加载、一次性救援进程、二次确认重启与脱敏诊断。
- **AC-5 辅助功能与长截图完好**：页面长截图自动平滑滚轮及辅助功能权限检测、授权引导、重置权限完整保留；通用页「辅助功能权限」说明收窄为「仅用于页面长截图自动平滑滚轮」。
- **AC-6 其余核心链路零回归**：区域截图、窗体截图、10 种标注、贴图与已关闭贴图历史恢复、内置 `pngquant`/`oxipng` 压缩、剪贴板单次发布全部通过验证。
- **AC-7 老配置无损读取**：含旧版 `translation`、`translateSelection`、`translateCapture` 的 `config.json` 在零迁移代码下无损解码，完整保留其余配置与热键（由新增单测锁定）。
- **AC-8 零测试覆盖流失**：4 处借用翻译夹具的回归测试改用普通 OCR 夹具通过；`panelFrame` 多屏负坐标钳制与 `GlobalHotkeyManager.registerBindings` 键盘/鼠标绑定与冲突保留为常驻单测。
- **AC-9 精确归因对比**：基于未改源码的 `42902c8` 与改后发布产物，同口径给出 `otool -L`、隔离进程 `vmmap` 特定框架脏页、主二进制字节数、符号总数、`Sources/` & `Tests/` 行数、测试结果对比表，并回填至 [ADR 0007](../adr/0007-remove-translation.md)。
- **AC-10 文档同步**：中英文 README 清理翻译描述、快捷键、框架与 `testTranslation`；[GLOSSARY.md](../../GLOSSARY.md) 不改。

## 完成定义（DoD）

1. **DoD-1 逐票绿灯提交**：在 `refactor/remove-translation` 分支先提交设计基线，再按 `01 → 04` 逐票落地；每票编译通过、对应测试全绿、勾选验收项并形成独立提交。
2. **DoD-2 三大隔离门禁全绿**：在隔离临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` 下全量跑通 `swift test`（0 失败）、`python3 scripts/test-release-policy.py`（`ok`）、`sh scripts/test-app-smoke.sh`（`smoke-test: ok` 且严格代码签名与内置压缩引擎有效）。
3. **DoD-3 残留零漏网**：全仓静态扫描确认 `Sources/` 与 `Tests/` 零 `import Translation` / `import NaturalLanguage`、零翻译死代码或误导提示文案。
4. **DoD-4 隔离与边界红线**：零干扰本机运行中的 `/Applications/iSnip.app`；不改动 `Info.plist` 版本号、`CHANGELOG.md`、`GLOSSARY.md` 与 `/Applications/iSnip.app`；不执行 `git push`；最终工作区干净并在汇报中如实列出实测输出与待人眼确认的视觉项。
