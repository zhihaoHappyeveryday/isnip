# 04: 清理用户文档、采集改后对照数据与全门禁验收

**What to build:** 同步清理中英文 README 中的翻译功能介绍、框架列表、快捷键速查与翻译自检命令；在隔离环境下通过全量单测、发布策略与打包冒烟门禁；完成改前（`42902c8`）vs 改后的精确归因指标实测对比并回填 ADR 0007，交付可复核的最终验收报告。

**Blocked by:** 03: 收缩配置、热键槽位与设置页分类

**Status:** ready-for-agent

- [ ] 更新中英文 README，移除划词翻译与截图翻译的功能说明、`Translation` 框架标注、`⌥D` / `⌥S` 快捷键条目、翻译自检命令以及仅针对翻译的隐私/致谢表述，保留离线 Vision OCR 与其余全部功能描述准确无误。
- [ ] 在隔离临时用户与临时目录下全量跑通单元测试、发布策略校验脚本与打包端到端冒烟脚本（含严格代码签名与内置 `pngquant`/`oxipng` 校验），0 失败且不干扰本机正在运行的 `/Applications/iSnip.app`。
- [ ] 核验发布版主二进制的动态库链接列表不再包含 `Translation`、`_Translation_SwiftUI`、`NaturalLanguage` 与 `libswiftNaturalLanguage`，且符号表无翻译控制器/选区读取残留。
- [ ] 汇总改前基线（`42902c8`）与改后的精确归因实测对比（动态库链接项、隔离进程特定框架脏页、主二进制字节数、符号总数、源码与测试行数、测试通过数与耗时）并回填至 ADR 0007 的实施后复核章节。
- [ ] 确认未改动应用版本号、`CHANGELOG.md`、`GLOSSARY.md` 与 `/Applications/iSnip.app`，未执行远端推送，工作区干净可审阅。

[设计规格](../../remove-translation-spec.md) · [执行清单](../README.md) · [ADR 0007](../../adr/0007-remove-translation.md)
