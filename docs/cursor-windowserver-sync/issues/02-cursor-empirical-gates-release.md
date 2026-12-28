# 02: 真实 App 光标实证、双轴复审、三门禁与 v1.0.18-beta-5 签名包

**What to build:** 用真实 `LSUIElement = true` macOS 进程验证冷启动不移动鼠标即可把屏幕真实光标同步为 `+`，完成 Standards + Spec 双轴代码复审与三道隔离验证门禁，并打包校验 `v1.0.18-beta-5` 双架构深度签名安装包。

**Blocked by:** 01: 遮罩光标 WindowServer 脱同步检测与有界同步

**Status:** ready-for-agent

- [ ] 对本次光标修复提交执行 Standards 与 Spec 双轴 `code-review`，修复全部有效问题并合入分支。
- [ ] 在隔离临时环境运行真实 `LSUIElement = true` 行为验证，实测冷启动静止入场与跨会话重进后 `NSCursor.currentSystem` 自动同步为 `crosshair`，且前台 App 未被抢走焦点，并将实测结果回填至光标规格文档。
- [ ] 在隔离临时 `HOME` / `CFFIXED_USER_HOME` / `TMPDIR` 下跑通三道门禁：`scripts/test-release-policy.py`、全量 `swift test`、`scripts/test-app-smoke.sh`，0 失败。
- [ ] 构建并严格深度校验 `v1.0.18-beta-5` 签名包（`arm64` + `amd64` `.dmg`/`.zip`/`.sha256` 及 `codesign --verify --deep --strict`），不触碰 `/Applications/iSnip.app`、`main` 或远端。
