# v1.0.18 内存与流畅度深度优化 · 执行清单与依赖

**状态：全部 5 张 Ticket 已完成并通过三门禁与同口径 Release 实测验收。** 分支：`refactor/remove-translation` · 改前基线：`269ddbe` · 最终代码提交：`e8d3be0`。[设计规格](../memory-smoothness-spec.md) · [ADR 0008](../adr/0008-async-single-clipboard-publication.md)

## 交付规则

- **每票绿灯**：4 条优化轨道彼此独立、无交叉文件争抢（仅轨道 B/C/D 触及 `ImageCodecs` 不同独立区域），每完成一张 Ticket 均须全仓编译通过、新增/回归测试全绿并独立提交。
- **零破坏与零画质退化保底**：所有贴图视觉元素、圆角投影、缩放锐度、隐藏贴图冷存（ADR 0005）、单次剪贴板发布、可逆标注接力、`F3` 与退出安全、长截图与离线 OCR（ADR 0006）不得出现任何功能或体验退化。
- **隔离实测**：全量单测、打包冒烟与改前/改后 Release 内存耗时对比均在隔离临时环境下执行，不干扰本机正在运行的 `/Applications/iSnip.app`，不修改 `Info.plist` 版本号、`CHANGELOG.md` 与 `GLOSSARY.md`，不推送远端。

## 依赖拓扑与可演示结果

`01`、`02`、`03`、`04` 四张垂直切片相互独立（均无前置阻塞，可按序推进）；`05` 在全部 4 张切片完成后统一执行改前 vs 改后实测对照与三大隔离门禁验收。

| 编号 / Ticket | 前置 | 可验证的用户结果 |
|---|---|---|
| [01 活跃贴图切 `CALayer` GPU 直出](issues/01-active-pins-calayer-gpu.md) | 无 | 活跃贴图消除重复 CPU 窗口缓冲（6 张 4K 贴图 App 内存降 2.4×–3.1×、整机净省 ~172 MB），缩放徽章显隐不再重绘整图；圆角双边框、阴影、横向抓手、超 `16,384 px` 长图裁切与 ADR 0005 隐藏冷存全部零退化。 |
| [02 剪贴板复制立即退场与后台编压单次发布](issues/02-async-single-clipboard-publication.md) | 无 | 普通截图按 `Enter`/`⌘C` 后遮罩在 `< 5 ms` 内消失不再卡屏，贴图与长截图复制主线程 0 冻结；后台编压回主线程经双守卫只写剪贴板 1 次，`F3`、剪贴板识字与退出均自动串行兜底不丢图不串图。 |
| [03 `F1` 毛玻璃 `vImage` 异步预构、并发 IPC 与聚光灯免离屏层](issues/03-capture-and-spotlight-hotpaths.md) | 无 | `F1` 首帧毛玻璃主线程耗时从 `42–47 ms` 降至 `< 2 ms`（`0/255` 像素完全一致），截屏窗口与内容枚举改为并发，聚光灯无重叠时省掉 5K 下 `~60 MB` 离屏层并提速 `1.4×`（重叠自动回退）。 |
| [04 WebP 无损编码紧凑打包流重构](issues/04-webp-compact-stream-encoder.md) | 无 | 5K WebP 导出临时内存峰值从 `+419.6 MB` 降至 `~120 MB`（降 ~3.5×）且提速 ~2×–3×，导出像素 100% 无损一致，保留 Retina EXIF DPI 与 `16,383 px` 上限回退。 |
| [05 全量实测对照回填与三门禁验收](issues/05-empirical-diff-and-full-gates.md) | 01, 02, 03, 04 | 在隔离环境下通过全量 `swift test`、发布策略校验与打包冒烟；用同口径 Release 实机数据对比 `269ddbe` 与最终提交并回填实证报告。 |

## 验收标准（AC）

- **AC-1 活跃贴图内存与视觉一致**：6 张高熵 4K 活跃贴图在 2× Retina 下 App `phys_footprint` 显著下降（目标 ≤ `160 MB`，较 `323.4 MB` 至少降 `2×`）且 `CoreAnimation`/`IOSurface` 重复缓冲归零，WindowServer 增量不抵消整机净收益；圆角、双层描边、无边框细线、窗口投影、横向抓手、缩放徽章、标注更新及 ADR 0005 隐藏冷存与恢复 100% 正常。
- **AC-2 超长图贴图安全**：单边超 `16,384 px` 的长图贴图能正常显示、窗内浏览、缩放与更新，不触发 GPU 纹理超限空白或崩溃。
- **AC-3 剪贴板退场与主线程零冻结**：截图按 `Enter`/`⌘C` 退场冲刷在后台编压完成前提交，遮罩 `< 5 ms` 离开屏幕；普通截图、贴图复制、长截图复制均不在主线程阻塞等待 PNG 编码或 `pngquant`；画质、DPI 与压缩档位字节级不变。
- **AC-4 剪贴板单次发布与并发边界**：无外部写入时单次复制严格使 `changeCount + 1`；连续复制 A→B（含文本）取消旧任务且不覆写 B；外部写入 C 改变 `changeCount` 时旧任务静默让路且不弹「已复制」；编压期间触发 `F3` 贴图、剪贴板识字或退出均等待在途复制落定（退出先中止慢量化回退原 PNG），不丢图、不串图、不破坏可逆标注接力与长截图单次原 PNG 保存契约。
- **AC-5 `F1` 毛玻璃与并发 IPC**：保留 `BoxBlurEngine.blur` 标量基准不动，毛玻璃背景走 `vImage` 6-pass（与标量参考最大像素差 `0/255`）并通过 `DispatchWorkItem` 异步预构与取消安全兜底，5K 首帧毛玻璃主线程耗时显著下降（目标 `< 5 ms`）；`displayReaders` 并发执行窗口与 `SCShareableContent` 枚举且既有槽位取消语义完好。
- **AC-6 聚光灯免离屏层正确性**：单洞及多洞（扩张 1 pt 不相交）走 `evenOdd` 路径、零离屏透明层分配（非圆角区 `0/255`、圆角边 `≤ 1/255`）；任意两洞相交或相邻 1 pt 内自动回退 `beginTransparencyLayer`，交集区域保持透亮不变黑。
- **AC-7 WebP 无损紧凑流**：5K 高熵图文导出峰值内存显著下降（目标增量 ≤ `160 MB`，较 `+419.6 MB` 至少降 `2.5×`）且速度显著提升（目标 `≥ 1.8×`）；多尺寸/含透明/高熵/纯色图经 ImageIO 往返解码逐像素 100% 一致，EXIF DPI 与 `16,383 px` 上限不变。
- **AC-8 保持不动边界**：离线 OCR（ADR 0006）、设置窗关闭保留行为、单窗口阴影与长截图缩略图均保持原样零改动。
- **AC-9 全量隔离门禁与实证对照**：隔离环境下 `swift test`（0 失败）、`test-release-policy.py`（ok）与 `test-app-smoke.sh`（ok + 严格深签名）全部通过，并产出同口径 `269ddbe` vs 最终提交实测对照表。

## 完成定义（DoD）

1. **DoD-1 逐票绿灯独立提交**：在 `refactor/remove-translation` 分支先提交本设计基线，获准实施后按 `01 → 05` 逐票落地，每票独立编译通过、新增/回归测试全绿、更新勾选状态并形成独立提交。
2. **DoD-2 三大隔离门禁全绿**：在隔离临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` 下跑通全量 `swift test`、`python3 scripts/test-release-policy.py` 与 `sh scripts/test-app-smoke.sh`。
3. **DoD-3 实证闭环**：同口径 Release 实机对照证明全部 4 条轨道达成预期内存与耗时收益，并诚实记录需人眼在真机 2× Retina 上目视复核的视觉项（如贴图圆角投影与缩小文字锐度）。
4. **DoD-4 边界红线零越界**：零干扰本机运行中的 `/Applications/iSnip.app`；不修改 `Info.plist` 版本号、`CHANGELOG.md`、`GLOSSARY.md` 与 `/Applications/iSnip.app`；不执行 `git push`；最终工作区干净。
