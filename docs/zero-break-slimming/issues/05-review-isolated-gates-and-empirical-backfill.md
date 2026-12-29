# 05: 双轴代码复审、三道隔离门禁与实测回填

**What to build:** 对前四票的全部改动完成 Standards 与 Spec 双轴代码复审、在完全隔离的临时环境下跑通三道质量门禁，并用仓库官方标尺与 Release 主二进制实测数据闭环回填 ADR 0009、Wiki 实测账本与设计规格。

**Blocked by:** 02: AirSnipCore 零退化去重与精度护栏, 04: 拆分 CaptureOverlayController 为 4 个职责文件

**Status:** ready-for-agent

- [ ] 完成 Standards（代码风格、无过度防御、无多余可见性外泄）与 Spec（逐条对照 AC-1~AC-8 与 9 项排雷清单）双轴复审并关闭全部阻塞问题。
- [ ] 静态复核 `Sources/` 对全部已清除生产无用符号与空转 ROI 链路零残留，`GLOSSARY.md`、`Info.plist`、`CHANGELOG.md` 与第三方依赖零改动。
- [ ] 在隔离临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` / `ISNIP_OUT_APP` 下全量通过三道门禁：`swift test`（0 失败且无新增跳过）、发布策略校验脚本、严格深签名打包冒烟（验证现役双压缩工具链路与端到端冒烟）。
- [ ] 使用官方标尺对照基线 `9d9c720` 与最终提交，将精确的 `Sources/` 物理行、SLOC、Release 主二进制字节数与三门禁结果回填至 ADR 0009、Wiki 实测账本与设计规格。
- [ ] 核验工作区洁净（仅保留原有未跟踪 `.scratch/`，无临时产物污染 `dist/`），本机 `/Applications/iSnip.app` 未受干扰且未推送远端。
