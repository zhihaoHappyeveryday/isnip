# 04: 仅明确写满才按空间止损

**What to build:** 哪怕只剩几十 MiB，只要没有写满错误，确认故障后仍有一次获救机会；空间提示与是否允许救援分开。

**Blocked by:** [03 只在疑似故障或同图手动二次空时探测](03-verified-probe.md)

**Status:** ready-for-agent

- [ ] 只在 OCR 实际失败后后台读取缓存根所在卷两项容量：volumeAvailableCapacityKey 和 volumeAvailableCapacityForImportantUsageKey。主动二次空须已知图检查也失败；普通空、启动、唤醒、正常成功、冷却拒绝及复制诊断均零读取。
- [ ] 只有失败链中明确 POSIX ENOSPC 或 Cocoa NSFileWriteOutOfSpaceError 才因磁盘直接阻止启动；嵌套证据同样生效。若已在 Worker 内才写满，停止本轮，不再追加。CR 1 / 9、裸码 28、容量数值和错误描述都不能代替。
- [ ] 容量替身覆盖 50、200、500、999、1536 MiB，另测更小、冲突及未知。确认引擎异常且无明确写满时每个独立案例允许 1 次并可交付；写满对照为 0 次。低空间不拦截本来成功的热请求。
- [ ] 回放 2200m 卷 37.9922 / 38.1055 MiB 和 700m 卷 33.0117 MiB 成功反例，以及 df 14.4414 MiB 下实验写 4 KiB 失败但热 PID 仍成功。不得把实验见证写入混入 OCR 错误链，不设数值禁线，不真实试写或接触私有目录。
- [ ] 低空间成功可附非阻塞轻提示，失败突出释放空间、重试、查看存储空间和诊断入口；跳转失败有手动导航。无低空间证据时不误报写满。正式集成和诊断分别由 06、11 验证。

[方案 Y+ · 规格验收组 E](../../ocr-cache-recovery-spec.md) · [任务清单](../README.md) · [ADR 0006](../../adr/0006-lazy-ocr-rescue-worker.md)
