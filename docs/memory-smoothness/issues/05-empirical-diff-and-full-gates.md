# 05: 全量实测对照回填与三门禁验收

**What to build:** 在 4 条优化轨道全部落地后，用统一隔离口径对改前基线（`269ddbe`）与最终提交进行 Release 实机对比测量，跑通全量单元测试、发布策略校验与打包冒烟三门禁，并将真实数据回填设计文档与 ADR 0008，输出一眼能看懂的实证验收表。

**Blocked by:** 01, 02, 03, 04

**Status:** ready-for-agent

- [ ] 核查全部不做范围未被误动：离线 OCR（ADR 0006）、设置窗关闭保留逻辑、单窗口阴影、长截图缩略图、`Info.plist` 版本号、`CHANGELOG.md` 与 `GLOSSARY.md` 均零改动。
- [ ] 在隔离临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` 下跑通全量 `swift test`（0 失败）。
- [ ] 运行 `python3 scripts/test-release-policy.py` 与 `sh scripts/test-app-smoke.sh` 全部通过（严格深签名、内置 `pngquant`/`oxipng` 与端到端冒烟有效）。
- [ ] 在同一台 M1（2× Retina）以同口径 Release 基准对比 `269ddbe` 与最终提交，实测汇总：6×4K 活跃贴图 App + WindowServer 内存、剪贴板复制退场与主线程阻塞时长、5K `F1` 首帧毛玻璃时长、5K 聚光灯耗时与离屏内存、5K WebP 导出峰值内存与耗时。
- [ ] 将改前 vs 改后实测对照表回填至 `docs/memory-smoothness-spec.md` 与 `docs/adr/0008-async-single-clipboard-publication.md`，勾选全部 Ticket 验收项并保持工作区干净（零干扰 `/Applications/iSnip.app`，不 `git push`）。
