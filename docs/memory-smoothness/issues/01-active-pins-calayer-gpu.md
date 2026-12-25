# 01: 活跃贴图切 `CALayer` GPU 直出

**What to build:** 将桌面活跃贴图窗口画布从 CPU 软件绘制升级为 `CALayer` GPU 直出，彻底消除每张打开贴图重复占用的窗口图形缓冲与徽章重绘开销，同时 100% 保留圆角双边框、窗口投影、横向拖动抓手、缩放锐度、超长图贴图浏览与 ADR 0005 隐藏冷存恢复体验。

**Blocked by:** None (can start immediately)

**Status:** done

- [x] 贴图画布改由图层托管承载图像内容（常规尺寸固定图像子图层等于窗口边界，并用左下原点归一化 `contentsRect` 映射可视区；关闭隐式动画，采用 `.linear` 过滤以规避 Apple Silicon `.trilinear` 触发 WindowServer `+490 MB` Mipmap 金字塔），消除全窗 CPU `draw(_:)` 缓冲分配。
- [x] 开启边框时的双层圆角描边、关闭边框时的细描边及横向拖动抓手改由零像素缓冲的纯 `CALayer` 边框/背景子图层绘制，重写 `viewDidChangeBackingProperties()` 同步全部子图层 `contentsScale`，确保跨 1×/2× 显示器拖动与缩放/主题切换均不发糊。
- [x] 缩放/透明度临时徽章拆分为仅覆盖徽章自身极小区域的独立子图层，显示期满立即卸载内容，不再触发整张贴图重绘。
- [x] 单边超过 GPU `16,384 px` 纹理上限的超长图贴图按左上原点像素坐标换算后采用可视区域裁切绑定（随窗内浏览与缩放更新），杜绝超限纹理白屏、黑屏或上下颠倒。
- [x] 窗口尺寸、圆角或图片更新后正确刷新窗口阴影；隐藏贴图冷存释放（ADR 0005）时 `detach()` 显式清空图像与徽章子图层 `contents`，并在恢复显示时无闪现还原图像与几何状态。
- [x] 贴图显示、可见性切换与可逆标注回归测试全部通过，新增覆盖超 `16,384 px` 长图显示/窗内浏览、边框/徽章更新及隐藏冷存图层清理的自动化验证。
- [x] Release 实测验证（`269ddbe` vs `e8d3be0`，真实 `PinManager`，`displayScale=1.0`）：6 张高熵 4K 活跃贴图 App `phys_footprint` 从 `275.3 MB` 降至 **`43.9 MB`**（降 `6.27×`，`CoreAnimation`/`IOSurface` 均为 `0 B`），WindowServer 增量持平 `+32 MB`，20 次连续滚轮缩放单帧中位数从 `17.40 ms` 降至 **`0.86 ms`**（提速 `20.2×`）。
