<div align="center">
  <img src="Assets/icon.png" width="112" height="112" alt="iSnip Icon" />
  <h1>iSnip</h1>
  <p><strong>轻量、极速的原生 macOS 截图标注、智能无损压缩与离线 OCR 翻译工具</strong></p>
  <p>
    <a href="https://github.com/zhihaoHappyeveryday/isnip/releases/latest"><img src="https://img.shields.io/github/v/release/zhihaoHappyeveryday/isnip?label=Release&color=0A84FF" alt="Latest Release" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-111827" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Arch-arm64%20%7C%20amd64-0F766E" alt="arm64 | amd64" />
    <img src="https://img.shields.io/badge/Swift-5.10-F05138" alt="Swift 5.10" />
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue" alt="License GPL-3.0" /></a>
  </p>
  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong>
  </p>
</div>

---

**iSnip** 基于纯原生 Swift（`AppKit` · `ScreenCaptureKit` · `CoreGraphics` · `Vision` · `Translation`）构建，不依赖 Electron 或 WebView 运行时，常驻菜单栏待机 **0% CPU**。开箱内置 `pngquant + oxipng` 双引擎压缩管线、端侧离线文字识别与系统级划词/截图翻译，支持中英双语实时切换，兼顾像素级标注精度与零打扰操作体验。

## 功能亮点

- **零抖动瞬时抓屏与独立窗体截图（`⌃A` / `⌃S` / `Space`）**
  - 按下全局热键（默认 `⌃A`）原亮度静默冻结当前画面，无全屏缩放抖动或变暗闪烁；配备 `11×11` 光学像素放大镜、实时尺寸读数与 `#HEX` / `RGB` 取色（`C` / `⇧C`）。
  - **独立窗体截图**：支持菜单栏「窗体截图」、全局热键 `⌃S`，或在普通截图未框选时按 **`Space`** 一键切换窗体模式（与 macOS 原生习惯一致）。基于 `ScreenCaptureKit` 独立窗口捕获管线（`desktopIndependentWindow`），**即使目标窗口被其他窗口半遮挡也能完整无遮挡截取**，原生保留透明圆角与苹果风格窗体阴影（按住 `⌥` 点击或设置开关可切换无阴影模式，叠放多窗口按 `Tab` 可穿透切换底层窗口），截取后可直接标注、复制、保存、置顶贴图或 OCR 识字。
- **内置 `pngquant + oxipng` 智能无损压缩（默认开启）**
  - 应用包内自带独立 `pngquant --speed 1` 与 `oxipng -o max --strip safe`，无需手工配置命令行环境。
  - 典型 `1.2 MB` Retina 高清截图可直降至约 `0.3~0.4 MB`（体积缩减 `60%~75%`），肉眼几乎无差异；支持切换 **视觉无损 / 均衡 / 高压缩** 三档。
  - **复制与保存双链路生效**：按 `Enter` 复制到剪贴板或按 `⌘S` 保存本地时均采用「0ms 瞬时输出 + 后台原子精压」两阶段管线，不阻塞界面。
- **默认位置静默直存（免弹窗打扰）**
  - 点击工具栏保存（`↓`）或按 `⌘S` 默认直接保存到 `~/Downloads`（或自定义目录），同名文件自动递增编号防覆盖，不再每次弹出询问框；按 `⇧⌘S` 或按住 `⌥` 点击保存可随时触发「另存为…」。
- **极简悬浮工具栏与 10 种矢量标注**
  - 精简悬浮主栏，二级线宽 / 字号 / 调色板与连续渐变 HSV 取色器按需展开；24 个工具栏槽位支持逐项显隐定制。
  - 内置 **矩形（可调圆角）、椭圆、直线、三次贝塞尔曲线箭头、平滑画笔、三次盒式高斯模糊、原生中文输入文本、自动递增序号、聚光灯、正片叠底荧光笔**，全部支持二次拖拽缩放与 100 步撤销重做。
- **页面长截图与自动翻页拼接（`⌃D` / `S`）**
  - 支持从菜单栏「页面长截图」或全局热键 `⌃D` 直接框选区域 / 点击窗口启动**自动平滑翻页长截图**，也可在普通截图中按 `S` 进入。
  - 内置无惯性像素级自动滚轮驱动、特征行峰值匹配（免疫大面积留白网页与右侧动态滚动条，支持固定侧边栏网页中栏回退拼接）、固定页眉 / 页脚自动剥离及**自动触底检测停止**；支持 `Space` 随时暂停 / 继续、三档速度切换（慢 / 标准 / 快）、滚轮手动补滚与 `⌘Z` 分段回退。
- **置顶贴图（`F3` / `⌃F3`）**
  - 支持将截图或剪贴板内容置顶悬浮对比，支持滚轮中心缩放、`⌘`/`⌃` + 滚轮调节透明度、高对比细边框开关、鼠标点击穿透及按 `Space` 原地补画标注。
  - 剪贴板纯文本可按原有空格、缩进和换行置顶。文字贴图上可用 `⌘⇧C` 或右键「复制原文」取回原文，用 `⌘C` 复制当前图片。
  - 剪贴板没有新内容时，按 `F3` 可恢复最近关闭且可读取的贴图，也能找回上次运行时关闭的贴图。「设置 → 截图 → 可恢复贴图数」默认 20 张，可在 0 到 50 张之间每次加减 5 张。设为 0 会清空并停用已关闭贴图历史。
  - 在「设置 → 关于 → 贴图历史目录」可打开历史目录或选择其他目录。默认保存在 `截图保存目录/iSnip Pin History/YYYY-MM-DD/`。自选后，日期文件夹直接建在选中的目录下。
- **端侧离线 Vision OCR 与二维码识别（`⌃F` / `T`）**
  - 支持直接框选识字、截图内识字、贴图按 `T` 识字、长截图整图提取及剪贴板 / 本地图片文件识别（「图片识字…」）。
  - 支持多语种实时切换（自动 / 简中 / 繁中 / English / 日本語 / 한국어）、段落软换行智能合并及二维码链接一键打开，**全程本地离线推理，绝不上传云端**。
- **划词翻译与 OCR 翻译（macOS 15+）**
  - 在其他应用中选中文字，按 `⌥D` 打开原文与译文浮窗；可在「设置 → OCR 与翻译」开启「划词后显示翻译按钮」，划选或双击取词后点击翻译。
  - 按 `⌥S` 框选屏幕，识别完成后自动翻译；普通 OCR、贴图识字、长截图识字和图片识字结果也可点击「翻译」。
  - 使用 Apple Translation，无需 API Key；支持编辑原文后按 `⌘Enter` 重译、按 `⇧⌘C` 复制译文、按 `Esc` 关闭。仅读取应用公开的选中文字，不模拟复制或改写剪贴板。

## 下载与安装

### 方式一：下载安装包（推荐）

1. 前往 **[GitHub Releases](https://github.com/zhihaoHappyeveryday/isnip/releases/latest)** 下载对应芯片架构的安装包：
   - **Apple Silicon（`M1` / `M2` / `M3` / `M4` / `M5`）**：`isnip-macos-arm64-v*.dmg`
   - **Intel / AMD（`x86_64`）Mac**：`isnip-macos-amd64-v*.dmg`
2. 打开 DMG，将 **iSnip.app** 拖入 `/Applications`。
3. 若首次打开提示未知开发者拦截，可在终端执行一次清除隔离属性：
   ```sh
   xattr -dr com.apple.quarantine /Applications/iSnip.app
   ```
4. 首次触发截图时，按提示在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启 **iSnip** 授权。

### 方式二：从源码编译安装

环境要求：**macOS 14.0+**、**Xcode Command Line Tools（Swift 5.10+）**。

```sh
git clone https://github.com/zhihaoHappyeveryday/isnip.git
cd isnip
sh scripts/install-local.sh --no-pull
```

## 默认快捷键速查

> 所有全局快捷键、截图内功能键及 10 项标注工具键均可在「设置 → 快捷键」中自由修改或清除。

| 场景 | 快捷键 | 功能说明 |
| :--- | :--- | :--- |
| **全局** | `⌃A` | 开始截图（未框选时按 `Space` 可切换窗体截图模式） |
| **全局** | `⌃S` | 独立窗体截图（`⌥`+点击切换阴影，`Tab` 切换叠放窗口） |
| **全局** | `⌃D` | 页面长截图（框选或点选窗口后自动翻页拼接） |
| **全局** | `⌃F` | 直接框选截图 OCR 识字 |
| **全局** | `⌥D` / `⌥S` | 翻译选中文字 / 框选 OCR 后自动翻译（macOS 15+） |
| **全局** | `F3` / `⌃F3` | 贴图或恢复 / 切换全部贴图边框 |
| **截图选区** | 右键 / `Esc` | 右键撤回未完成的选择，或清除未标注的选区并重选；有标注或编辑历史时保留，没有选区时退出。按 Esc 可取消截图。 |
| **选区与输出** | `Enter` / 双击选区 | 复制截图到剪贴板并完成 |
| **选区与输出** | `⌘S` / `⇧⌘S` | 静默保存到默认目录 / 弹出「另存为…」 |
| **选区与输出** | `S` / `T` | 进入页面长截图（`Space` 暂停/继续，`Enter` 保存并复制） / 识别选区文字 |
| **选区与取色** | `C` / `⇧C` | 复制光标处像素 `#HEX` / `RGB` 色值 |
| **选区与微调** | `⌥ + 方向键`（配 `⇧` 5px） | 像素级微调选区尺寸；`⇧F1` 重新抓屏 |
| **标注编辑** | `1` – `0` | 快速切换 10 种矢量标注工具 |
| **标注编辑** | `⌘Z` / `⇧⌘Z` / `Delete` | 撤销 / 重做 / 删除当前选中标注 |
| **置顶贴图** | `Space` / `T` / `Esc` | 原地补画标注 / 贴图识字 / 关闭当前贴图 |
| **置顶贴图** | `滚轮` / `⌘ + 滚轮` | 中心平滑缩放 / 调节贴图透明度 |

## 仓库目录结构

```text
isnip/
├── Package.swift          # SwiftPM 工程定义（AirSnipCore 核心库 + iSnip 可执行程序）
├── Info.plist             # 应用包元数据、版本号与权限说明
├── Assets/                # 应用图标与内置静态资源
├── Sources/
│   ├── AirSnipCore/       # 核心引擎：矢量标注模型与渲染、PNG/WebP 编解码与双引擎压缩、长截图拼接、离线 OCR、多语言
│   └── AirSnipApp/        # 原生界面：零抖动冻结覆盖层、极简中性设计系统、置顶贴图、OCR/翻译浮窗、设置面板
├── Tests/
│   └── AirSnipCoreTests/  # 标注撤销、压缩管线、长截图拼接、OCR 排版与配置兼容性单元测试
├── Vendor/                # 应用内嵌独立压缩工具（pngquant / oxipng 及依赖动态库）
└── scripts/               # 打包签名、端到端冒烟测试、发布策略校验、本机安装与 Release 发布脚本
```

## 本地开发与验证

```sh
# 1. 构建 iSnip.app、校验签名与内置压缩引擎，并运行打包冒烟测试
sh scripts/test-app-smoke.sh

# 2. 运行核心库单元测试与发布策略检查
swift test
python3 scripts/test-release-policy.py

# 3. 单独重跑翻译冒烟测试（仅使用已安装的语言包）
ISNIP_PACKAGED_APP="$PWD/dist/iSnip.app" swift test --filter PackagedSmokeTests/testTranslation

# 4. 打包并安装到本机 /Applications/iSnip.app
sh scripts/install-local.sh --no-pull
```

## 隐私与开源许可

- **零联网采集**：截图、标注、图像压缩、OCR 文字与二维码识别均 100% 在本机离线完成（仅在启用「自动检查更新」时访问 GitHub Releases API 查询最新版本号）。
- **系统翻译**：使用 macOS Translation 框架；首次下载语言包需要联网，语言支持由系统提供。划词按钮默认关闭，开启后只在用户选择文字时尝试读取选区。
- **实现参考**：[Easydict](https://github.com/tisfeng/Easydict) 的辅助功能取词、Vision OCR 与 Apple Translation 方案；iSnip 直接使用系统框架，未引入 Easydict 的依赖或多服务架构。
- **开源协议**：本项目源码遵循 [GPL-3.0-only](LICENSE) 许可证；应用包内嵌命令行工具遵循各自开源协议（`pngquant` GPL-3.0、`oxipng` MIT）。

---

<div align="center">
  社区与交流：<a href="https://linux.do"><strong>LINUX DO</strong></a>
</div>
