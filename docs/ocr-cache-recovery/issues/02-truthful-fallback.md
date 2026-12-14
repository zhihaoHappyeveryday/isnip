# 02: 逐阶段配置 CPU，保留语言与真实错误

**What to build:** 遇到识别异常时仍尽可能保住完整语言结果。失败后能区分图片、引擎执行与明确写满，不再只看到最后一层提示。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 接纳时冻结 OcrConfig.language、detectBarcodes 和有效识别策略。自动五语言有序，显式语言与英文保持原顺序和重复规则；保留原纠错、自动检测和 revision 语义。
- [ ] 独立请求依次为默认 accurate、CPU accurate、严格 fast。逐阶段从 supportedComputeStageDevices 确认和设置 CPU；查询失败、阶段为空、某阶段不支持、设置或执行抛错都可区分，不能把默认执行记成 CPU。条码共用该逻辑时也保留错误。
- [ ] 模拟阶段能力混合、语言查询错误、仅英文支持及任一 CJK 标签缺失：完整支持时英文 fast 仍可成功，中日韩不被静默丢弃。取消不降级，正常空不当成抛错。
- [ ] 保留并发首错、每一级域/码与单个及多个底层错误，处理重复和循环。覆盖直接或 iSnip.OCR/1 包装的 TextRecognition.CRImageReaderError Code 1 / 9、其他明确非图片执行故障、VNErrorDomain Code 13、同码异域和权限异常。不解析 E5RT 文本、不把 CR 9 当作 ENOSPC。
- [ ] 回放已加载后失效的 CPU accurate 6/6、Revision 2 4/4 失败观测。不能把 CPU 当必然恢复手段，也不增加 revision 降级分支。主路径任一合法层成功就不触发救援。

[方案 Y+ · 规格验收组 B、C](../../ocr-cache-recovery-spec.md) · [任务清单](../README.md) · [ADR 0006](../../adr/0006-lazy-ocr-rescue-worker.md)
