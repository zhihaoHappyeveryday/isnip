# 01: 首次使用才加载，正常识别留在主进程

**What to build:** 只截图或贴图时不加载 OCR 模型。全部正常识字入口沿用主进程热路径，不为救援准备图片或进程。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 移除 AppMain.bootstrap() 到 OCRBubbleManager.prewarm() / LocalVisionOCR.prewarm() 的启动调用和无用预热任务。迁移依赖原预热的基准和生命周期测试，显式准备测试热态。
- [ ] 启动、唤醒、普通截图、OCR/翻译框选取消、选图取消、划词翻译均为 0 次 OCR 模型准备、0 次查盘、0 个 Worker。无预测性拉起、保活定时器或休眠监听。
- [ ] 核对 ⌃F、工具栏/T、⌥S 截图翻译、贴图及再次标注、长截图、剪贴板、文件和设置入口。沿用可注入整图识别；正常请求不做 IPC、额外整图拷贝或结果哈希缓存。
- [ ] 首次加载较慢时进度与取消可用；正常自动复制、关闭和翻译不退化。连续识别保持同主 PID。以隔离 Release 首用前 42.49 → 11.80 MiB、首张 243.4 → 369.1 ms、后续 99.6 → 95.2 ms 为对照，不宣称用后卸载；正式测量由 12 完成。

[方案 Y+ · 规格验收组 A](../../ocr-cache-recovery-spec.md) · [任务清单](../README.md) · [ADR 0006](../../adr/0006-lazy-ocr-rescue-worker.md)
