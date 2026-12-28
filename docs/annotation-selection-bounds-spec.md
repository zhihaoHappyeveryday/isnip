# 标注选区边界统一约束设计规格（Annotation Selection Bounds）

**状态**：已完成实施、双轴复审与三道隔离门禁验收（623/623 全绿）
**目标分支**：`refactor/remove-translation`（基于 `3f5bed5`）
**执行清单**：[docs/annotation-selection-bounds/README.md](annotation-selection-bounds/README.md)

---

## 1. 问题诊断（代码实证）

- **现状不一致**：
  - 新建标注（`.drawingNewAnnotation`）把鼠标终点夹在选区 `sel` 内，拖不出去；
  - 松手后的二次编辑（`.movingObject`、`.resizingObject`、`.draggingEndpoint`、`.adjustingCurveControl`）及键盘方向键微调（`nudgeSelected`）仅夹在屏幕 `bounds` 内，可以拖出选区；
  - 标注渲染又按选区 `ctx.clip(to: sel)` 裁切，导致出现「红线在白框边断掉、蓝点手柄飞出选区外」的视觉割裂。
- **经 `/grill-with-docs`（Q2–Q6）与 Shift-Left 实证收口**：
  - 若放开「允许拖出选区」，会引入 6 个真实坑（首次画箭头/直线/画笔/序号越界盲画、贴图窗外透明穿透且无法扩框、整对象拖出成隐形幽灵与聚光灯整图涂黑、下方工具栏永久盖死手柄、`Blur`/`Text` 不一致、贴边误触）。
  - 最终拍板走 **方案 B（全场景一律限制在当前选区内）**，并经二次 Shift-Left 去重瘦身，砍掉 2 处低频过度防御（文字撞 `10/96 pt` 字号极限二次回夹、`.movingObject` 重构整对象快照），收口为 **~60 行局部改动**。

---

## 2. 已拍板的设计决策与保留防线（5 处精简版）

1. **统一约束范围（Q3）**：覆盖全部模式（普通截图、贴图窗内编辑、长图/单图二次编辑、孤立单窗）与全部标注手势（新建、整体移动、8 点缩放、拖端点、调弧度、方向键微调），全部以文档空间选区 `docSel = documentProjection.documentRect(sel)` 为界。
2. **弯箭头控制点一并入框（Q4 + 防线 #1）**：
   - 增加 `controlBounds`（对 `.arrow` 取 `{from, c1, c2, to}` 4 点外接框，其余类型同 `boundingBox`），移动与方向键微调按 `controlBounds` 约束；
   - `.adjustingCurveControl` 直接将 `c1`/`c2` 夹进 `docSel`；`.draggingEndpoint` 拖动弯箭头端点连带平移相邻控制点后一并夹进 `docSel`。按贝塞尔凸包性质保证整根红箭身和全部蓝色手柄 100% 不出白框。
3. **非破坏性缩框与防瞬移平移（Q5 + 防线 #2）**：
   - 允许自由缩小和平移白框，不阻挡、不挪动、不变形既有标注（保持锚定原画面像素）；
   - 移动与方向键微调统一按 `minDx = min(0, docSel.minX - box.minX)`、`maxDx = max(0, docSel.maxX - box.maxX)`（Y 轴同理）夹持：框内对象严格锁在 `docSel` 内，若因缩小白框或缩放贴图浏览已有部分伸出框外，则禁止继续外移、允许平滑往回拉且绝不瞬移或压扁；方向键顶墙可走步长为 `(0, 0)` 时直接 `return`，零重绘、零脏 `nudge` 窗口。
4. **`Shift` 吸附绝不冲出选区（防线 #3）**：
   - 保留原有公开 `GeometrySnap.squareCorner` / `snapDirection` 与选区 `computeResizedRect` 不变（零影响选区操作）；
   - 专供标注新增带 `in bounds: ASRect` 约束的正方形（按 `min(side, 可用宽, 可用高)` 截断）、45° 射线求交截断与对象等比缩放锚点限幅，既保真方形/真 45°/真等比，又绝不出框。
5. **序号圆徽章贴边不切半圆（防线 #4）**：
   - 新建 `.number` 时按 `r = badgeRadius` 将圆心夹进 `docSel.insetBy(dx: r, dy: r)`（选区小于直径时取选区中心），落点即完整在框内，拖动无跳变。
6. **文档与红线（Q6）**：不改 `GLOSSARY.md`、不新建 ADR，不改 `AnnotationObject` / `Snapshot` 持久化格式，不触碰 `AnnotationRenderer.swift`、`ImageCodecs.swift`、`Longshot*`、`OCR*`、`Settings*`、`Info.plist`、`CHANGELOG.md` 与 `/Applications/iSnip.app`。

---

## 3. 验收标准（AC）与完成定义（DoD）

### AC（验收标准）
- **AC-1 全手势一致不出框**：普通截图与贴图/长图/孤立窗锁定编辑下，新建、整体移动、8 点缩放、拖端点、调弧度控制点、方向键微调均无法把标注几何或蓝色控制手柄移出当前选区 `docSel`。
- **AC-2 `Shift` 吸附与弯箭头严格守界**：按住 `Shift` 新建正方形/正圆、45° 直线/箭头/序号引导线、以及对象等比缩放触边时均保持正确比例/角度且不越界；弯箭头整体移动、拖端点连带平移及调弧度后，`from`/`to`/`c1`/`c2` 全部在 `docSel` 内。
- **AC-3 序号贴边与顶墙零脏刷**：贴边点击新建序号圆徽章完整落在选区内不切半圆；方向键顶墙继续按不触发重绘与多余 `revision` 递增。
- **AC-4 非破坏性缩框与零跨功能回归**：缩小/平移白框不被已有标注阻挡、不挪动既有标注像素锚点；对部分伸出框外的既有标注仅禁继续外移、允许往回拉且不瞬移压扁；选区创建/缩放/移动与既有全部测试 0 回归。

### DoD（完成定义）
- **DoD-1 收敛精简提交**：仅改核心几何与覆盖层控制器及对应单测（约 60 行生产代码），按 `01 → 02` 绿灯提交于 `refactor/remove-translation`，工作区干净。
- **DoD-2 单测全覆盖**：`AirSnipCoreTests` 与 `AirSnipAppTests` 覆盖全部 AC 场景并通过。
- **DoD-3 复审与三道隔离门禁全绿**：双轴 `code-review` 无阻塞问题；隔离环境下全量 `swift test`、`test-release-policy.py`、`test-app-smoke.sh` 全部通过。

---

## 4. 实证验收记录（`3f5bed5` → `4e1b944`）

| 场景 | 改造前（`3f5bed5` RED 实测） | 改造后（`4e1b944` GREEN 实测） |
|---|---|---|
| `Shift` 正方形贴右边新建（`[100..300]`） | 越出到 `maxX = 370.0`（`width = 100`） | 截断在 `maxX = 300.0`，真方形 `30 × 30` |
| `Shift` 45° / 11° 箭头跨右墙新建 | 越出到 `317.01` 或先夹后偏角 | `45°` 精确停在 `(300, 190)`，`11°` 精确停在水平 `(300, 175)` |
| 弯箭头拖 `c1` / 拖端点 / 整体移出选区 | `c1.y = 20`、`to.x = 450`、`c2.x = 410`、移动后 `maxX = 650, minY = -71.25` | 4 点全部留在 `[100..340] × [100..280]` 内，弯箭头保持弯曲 |
| 方向键顶墙继续按（`Shift + → / ↑`） | `revision` 从 `4 → 6`，触发 `1` 次图层重绘 | `revision` 保持不变，`observeLayerDraw` 回调 **`0` 次** |
| 对象 `Shift` 等比缩放（`2:1`）& 自由缩放 | 冲出到 `460 × 290` / `420 × 350` | 严格锁在 `[100..300] × [100..220]`，`Shift` 精确保持 `180 × 90`（`2.0`） |
| 贴边新建序号圆徽章 & 窄选区 | 圆心贴边半圆被裁 | 按 `badgeRadius` 内缩至 `300 - r`；窄选区（`width = 24 < 2r`）精确居中 `112.0` |
| 缩框后再拖部分越界对象 | 自由外移逃逸 | 缩框零挪动既有标注；继续外推停原位不瞬移，回拉平滑入框 |
| 三道隔离门禁 | — | `release-policy` ok；全量 `swift test` **623/623**（Core `146` + App `477`，0 失败）；`test-app-smoke.sh` ok |
