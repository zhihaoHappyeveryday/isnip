# 截图首帧光标 WindowServer 同步 · 执行清单与依赖

**状态：2 张票全部实施、双轴复审、真实 `LSUIElement` 窗口实测、三道隔离门禁与 `v1.0.18-beta-5` 深度签名包均已完成。** 分支：`refactor/remove-translation` · 基线：`c49a856`。[光标规格与实证补录](../capture-overlay-cursor-spec.md)

## 交付规则

- **两票精简切片、零私有 API**：生产改动收敛在 `CaptureSessionCoordinator` 光标提交路径（~30 行），不强行 `NSApp.activate`、不碰私有 SkyLight SPI、不改 `GLOSSARY.md`、不新建 ADR、不碰 `Info.plist` / `CHANGELOG.md` / `/Applications/iSnip.app`。
- **双层实证验收**：确定性单测接缝 + 真实 `LSUIElement = true` `.app` 的 `NSCursor.currentSystem` 屏幕实测 + 三道隔离门禁，全部在独立临时环境执行。

## 依赖拓扑与可演示结果

| 编号 / Ticket | 前置 | 可验证结果 |
|---|---|---|
| [01 遮罩光标 WindowServer 脱同步检测与有界同步](issues/01-cursor-windowserver-sync.md) | 无 | 全 5 个截图/标注入口在冷启动无提交权、`Esc` 重进残存缓存、失焦/菜单返回及副屏非 key 场景下均自动破缓存同步成正确系统光标，退场零残留写入，既有与新增确定性光标单测全绿。 |
| [02 真实 App 光标实证、双轴复审、三门禁与 v1.0.18-beta-5 签名包](issues/02-cursor-empirical-gates-release.md) | 01 | 完成双轴 `code-review` 修复、真实 `LSUIElement = true` `.app` 屏幕光标实测、三道隔离门禁全绿，并产出深度签名 `v1.0.18-beta-5` 安装包与实证回填。 |
