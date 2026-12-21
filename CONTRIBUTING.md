# Contributing to Skypro / 贡献指南

感谢参与 Skypro！提交 PR 前请务必遵守以下三条仓库红线：

---

## 1. 全局设计红线：宁可不开，绝不错杀（No False Kills）

> **功能如果无法完整、安全地启用，就保持关闭或直通放行；绝不允许以“拦截、吞掉、误删”的方式破坏用户的正常输入或系统环境。**

具体落地约束：
- **绝不吞掉离线输入**：当虚拟 HID 驱动异常离线或未就绪时，**禁止丢弃/黑洞化**键鼠事件；必须释放已按住的虚拟按键/鼠标状态并原样放行，同时锁定保护开关直至就绪。
- **三层 EventTap 齐备才启用**：HID / Session / AnnotatedSession 任一层创建失败即整体回滚重试，绝不以半残状态运行。
- **绝不错杀系统键**：保持内置音量、亮度等 `kCGEventSystemDefined` 系统快捷键原生可用。
- **绝不误删用户原有软件**：卸载前必须核对安装清单（`SDInstallKarabinerPkgInstalled`），如果用户机器原本就装过独立版 Karabiner，只清理 Skypro 自己的服务与目录，保留原有驱动；安装脚本也不得按进程名强杀第三方共享守护进程。
- **清理失效 ad-hoc TCC 必须先做双重保护**：仅当主安装路径（`/Applications/Skypro.app`）且新鲜子进程探测确认真正未授权时，才允许清理旧的假授权条目，绝不误伤已生效的正式授权或未重启的新授权。

---

## 2. macOS 版本兼容性集中管理

所有因 macOS 大/小版本差异引发的兼容策略，**禁止散落写死在业务代码中**：
1. 必须统一收口在 [`src/common/sd_macos_compat.h`](src/common/sd_macos_compat.h) 与 [`src/common/sd_macos_compat.m`](src/common/sd_macos_compat.m)；
2. 启动日志必须能直接看到当前 macOS 版本与命中的兼容策略；
3. 同步更新 [`docs/COMPATIBILITY.md`](docs/COMPATIBILITY.md) 版本兼容矩阵并注明实测版本。

---

## 3. 安全、构建与隐私基线

- **本地 IPC 鉴权**：所有本地 Unix Socket 与 Endpoint 文件必须 `0600` 属主独占，并做 `getpeereid()` 同 UID 校验。
- **驱动包供应链校验**：离线驱动 `.pkg` 必须同时通过固定 **SHA-256 哈希**与 Apple 公证 **Developer ID Installer Team ID** 校验，严禁信任裸 URL 或残缺缓存。
- **匿名开源签名**：默认构建与 Release 保持匿名 ad-hoc 签名（`CODESIGN_ID=-`），不嵌入个人证书或 Team ID。
- **零第三方应用名**：源码、测试、文档与提交信息中不得出现任何特定第三方商业软件名称。
- **必过检查**：提 PR 前在本地跑通 `SKIP_BUNDLE_PKG=1 make test`（并确保无新增编译警告）。
