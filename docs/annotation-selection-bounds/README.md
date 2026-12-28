# 标注选区边界统一约束 · 执行清单与依赖

**状态：已完成全部两票实施、双轴复审与三道隔离门禁验收（623/623 全绿）。** 分支：`refactor/remove-translation` · 基线：`3f5bed5`。[设计规格](../annotation-selection-bounds-spec.md)

## 交付规则

- **两票垂直切片、精简克制**：砍掉 2 处低频过度防御，生产代码控制在 ~60 行局部改动、零新文件与零新抽象；每票独立编译通过、新增/回归测试全绿并独立提交。
- **零越界红线**：不改 `GLOSSARY.md`、不新建 ADR、不改持久化结构，不碰 `AnnotationRenderer` / `ImageCodecs` / `Longshot*` / `OCR*` / `Settings*` / `Info.plist` / `CHANGELOG.md` 与 `/Applications/iSnip.app`；全部验证在隔离临时环境执行。

## 依赖拓扑与可演示结果

| 编号 / Ticket | 前置 | 可验证结果 |
|---|---|---|
| [01 标注几何选区边界约束核心能力](issues/01-annotation-bounds-geometry.md) | 无 | 在核心层提供纯几何选区约束原语（含弯箭头 4 点 `controlBounds`、选区内 `Shift` 正方形/45° 射线截断、防瞬移平移步长夹持与弯箭头端点连带控制点夹持），不破坏原有公开签名，核心单测全绿。 |
| [02 全场景标注交互统一接入与三门禁验收](issues/02-overlay-unified-selection-bounds.md) | 01 | 将新建（含 `Shift` 吸附与序号圆心内缩）、移动、8 点/等比缩放、拖端点、调弧度、方向键微调统一接入文档空间选区约束，保持缩框非破坏性与选区交互 0 回归；完成 App 单测、双轴复审与三道隔离门禁验收。 |

## 验收标准（AC）

- **AC-1**：普通截图与贴图/长图/孤立窗锁定编辑下，全部标注手势均严格留在当前选区 `docSel` 内，无蓝点手柄飞出框外。
- **AC-2**：`Shift` 正方形/45°/等比缩放触边保持真比例与真角度且不越界；弯箭头 `from`/`to`/`c1`/`c2` 在移动、拖端点、调弧度后全部在 `docSel` 内。
- **AC-3**：贴边新建序号徽章完整留在框内不切半圆；方向键顶墙继续按零重绘、零脏 `revision`。
- **AC-4**：白框可自由缩小/平移不阻挡不挪动既有标注；已有伸出框外对象禁继续外移、允许往回拉且不瞬移压扁；既有选区交互与全量测试 0 回归。

## 完成定义（DoD）

1. **DoD-1**：按 `01 → 02` 逐票绿灯提交于 `refactor/remove-translation`，工作区干净。
2. **DoD-2**：核心层与 App 层新增单测覆盖全部 AC 场景并全部通过。
3. **DoD-3**：双轴 `code-review`（Standards + Spec）无阻塞问题，隔离环境下全量 `swift test`、`test-release-policy.py`、`test-app-smoke.sh` 全绿。
