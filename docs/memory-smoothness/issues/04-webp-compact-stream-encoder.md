# 04: WebP 无损编码紧凑打包流重构

**What to build:** 重构纯 Swift 无损 WebP（VP8L）编码器内部数据结构，消除 5K 导出时 `+419.6 MB` 的巨额临时内存尖峰并显著提速，同时保持公开接口签名、100% 无损解码一致、Retina EXIF DPI 元数据与 `16,383 px` 维度上限回退不变。

**Blocked by:** None (can start immediately)

**Status:** ready-for-agent

- [ ] 取消编码过程中的整幅中间 `ARGB` 数组副本，改为直接从 RGBA 像素指针按需计算 Subtract-Green 像素值。
- [ ] 用紧凑 4 字节打包 `UInt32` 流（13-bit 拷贝长度 `0...4096` 或 12-bit `length - 1` + 17-bit 距离码 `≤ 65656`，总 ≤ 30 bit）配合 1-bit 标志位图取代 24 字节 `enum Op` 数组，初始容量按 `min(count, 262_144)` 起步按需增长避免稀疏大图过度预分配，在单遍 LZ77 扫描中直接产流。
- [ ] 将受限 Huffman 码长构建中的循环全量排序替换为轻量最小堆，确保生成码长始终满足 `maxBits` 上限且与既有前缀编码格式完全兼容。
- [ ] 公开编码方法签名、EXIF Retina DPI 写入、`16,383 px` 上限报错与 PNG 回退逻辑完全不变。
- [ ] 补齐涵盖纯色（验证 `bestLen == 4096` 满长拷贝边界）、高熵图文、含半透明 Alpha 通道、奇数宽高与边界距离码的 ImageIO 往返解码逐像素一致测试。
- [ ] Release 实测验证：5K 高熵图文 WebP 导出峰值内存增量从 `+419.6 MB` 降至 `≤ 160 MB`（降 `≥ 2.5×`），编码耗时提速 `≥ 1.8×`。
