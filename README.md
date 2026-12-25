<div align="center">

<img src="docs/assets/logo.png" width="92" height="92" alt="Skypro Logo" />

# Skypro

**防止被 AI Computer Use 点击的软件检测 —— 全程无任何 Hook，更安全地使用 Computer Use**<br/>
*全程无任何 Hook · 零进程注入 · 免关 SIP · 纯内核虚拟 HID · Apple Silicon (`arm64`)*

[![macOS](https://img.shields.io/badge/macOS-13%20Ventura%20%7C%2014%20Sonoma%20%7C%2015%20Sequoia%2B-000000?logo=apple&logoColor=white)](#支持版本与环境要求)
[![Arch](https://img.shields.io/badge/架构-Apple%20Silicon%20(arm64)-2563EB)](#支持版本与环境要求)
[![Input](https://img.shields.io/badge/输入-DriverKit%20内核虚拟%20HID-0D9488)](#架构原理)
[![License](https://img.shields.io/badge/License-MIT-4F46E5)](LICENSE)
[![免责声明](https://img.shields.io/badge/声明-免责声明-64748B)](#免责声明)

**简体中文** | [English](README.en.md)

</div>

---

## 架构原理

![Skypro 架构原理拆解 — 底层窗口镜像与内核虚拟 HID](docs/assets/architecture-exploded-zh.webp)

- **底层窗口镜像（左）**：E-Core 线程全局扫描 `sharingType = none` 窗口，通过 `SkyLight` 抓取像素并在其正下方渲染鼠标穿透的 `readOnly` 镜像窗（`NSWindowBelow`）；拖拽瞬间自动隐藏防露边，后台自动降帧省电。
- **内核虚拟 HID（右）**：P-Core 三层实时 EventTap 提前吞掉软件合成事件（含 `MouseMoved`），由 `SkyproHIDBridge` 交给 Apple 公证驱动 `Karabiner-DriverKit-VirtualHIDDevice v9.0.0` 在 `IOHID` 内核层原生产生硬件事件；真实物理键鼠走 `<100 ns` 快路径直通。

---

## 核心特性

- **防止被 Computer Use 点击的软件检测（全程无任何 Hook）**：软件点击与输入均在内核 `IOHID` 层原生生成，受保护窗口在系统边界底层镜像；**全程无任何 Hook、零进程注入、不改动目标应用、免关 SIP**，更安全地使用 AI Computer Use。
- **纯内核虚拟 HID 输入**：软件合成事件统一在 macOS `IOHID / DriverKit` 内核层原生重建为真实硬件事件，零应用层特征残留。
- **三道强制准入门槛**：启动自动校验**屏幕录制 + 辅助功能 + 内核虚拟 HID**，未全部就绪前锁定保护功能。
- **全路径 UUID 隔离**：除 `/Applications/Skypro.app` 外零固定路径：
  - 控制 Socket：`$TMPDIR/<uuid>.sock`（`0600`，首次启动随机生成并固定）
  - Bridge Socket：`/Library/Application Support/<uuid>/b.sock`（`0600`，安装期随机 UUID 目录隔离 + 双向 `getpeereid` 鉴权）
  - 应用日志：`~/Library/Logs/<uuid>/<uuid>.log`（`0700` / `0600`）
  - 系统支持目录、LaunchDaemon 与守护进程日志：安装期全 UUID 随机化
- **Swift (SwiftUI) + OC/C 混编架构**：原生 SwiftUI 状态栏极简面板 + 紧贴系统设置边框的「拖拽即授权」引导小窗，底层保持零开销 `-O3` C/OC 实时引擎。
- **独立双开关与三态图标** — 权限就绪后可独立开关 **防截屏窗口镜像** 与 **内核虚拟 HID**，状态栏小飞机同步呈现三态（0 空心 / 1 半黑 / 2 全黑），右键保留单一「**全部开启 / 全部暂停**」总控。全程遵循「**宁可不开，绝不错杀**」原则（不拦截系统音量/亮度键、不卡第三方输入法修饰键）。
- **内置状态联动测试面板**：点底栏「**测试**」直接打开内置独立测试窗口（免额外下载、免额外授权），运行中按钮自动切换为「**关闭测试**」且与主程序生命周期强绑定；默认开启防截屏，实时捕获点击来源软件名 / PID 与 `f41 / f87 / f42 / f45`。
- **供应链与本地通信加固**：本地 Control / Bridge Socket 均采用 `0600` + `getpeereid` 同用户 UID 鉴权；离线内置驱动 `.pkg` 强制校验固定 **SHA-256 + Apple 公证 Team ID**；卸载按安装清单保留用户原有的独立版 Karabiner 不误删。
- **集中式 macOS 版本兼容管理**：针对 macOS 13–14 与 15+（含 15.8 / 26+）的抓帧选项（`0x4` / `0x5`）及系统快捷键差异统一收口管理，详见 [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md)。
- **三重防卡键保护**：物理点击或按 `Esc` 立即复位；按键/鼠标空闲自动释放（1.5s / 3.0s）；退出同步硬件复位。

---

## 支持版本与环境要求

| 项目 | 要求 |
|---|---|
| **macOS 版本** | **macOS 13 Ventura / macOS 14 Sonoma / macOS 15 Sequoia 及以上** |
| **芯片架构** | **Apple Silicon (`arm64`)** — M1 / M2 / M3 / M4 |
| **SIP 状态** | **保持开启**（无需关闭 SIP） |
| **系统权限** | 屏幕录制 + 辅助功能 |
| **内核驱动** | [Karabiner-DriverKit-VirtualHIDDevice](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice) v9.0.0（App 内置一键安装与卸载） |

---

## 免责声明

> **本项目不针对任何特定软件或平台，仅提供更底层的通用画面获取与点击输入能力。**

1. **中立通用定位**：Skypro 是一个通用的 macOS 系统级底层工具，**不针对、不专门适配、不逆向、不 Hook、不注入也不修改任何特定的第三方软件或服务**。本软件仅在用户主动授予 macOS 系统权限（屏幕录制、辅助功能及 Apple 公证内核虚拟 HID 驱动）的前提下，在系统边界提供通用的窗口画面获取（底层镜像）与内核级虚拟 HID 键鼠事件中继能力，全程免关 SIP、100% 本地运行。
2. **合法合规与责任自负**：本项目仅供个人在自有设备上进行技术研究、无障碍辅助与合法合规的桌面自动化测试使用。使用者应自行遵守所在地法律法规及所使用各类软件/平台的服务协议；因使用或滥用本软件所引发的一切直接或间接后果（包括但不限于账号受限、服务中止、数据损失或第三方纠纷），均由使用者自行承担，项目作者及所有贡献者不承担任何法律或连带责任。
3. **按「现状」开源**：本软件基于 MIT 协议按「现状（AS IS）」免费开源提供，不对任何特定第三方软件的兼容性或任何特定用途的适用性作明示或暗示的担保。

---

## 快速使用

1. 前往 [Releases](https://github.com/tu95/Skypro/releases) 下载 **`Skypro-v0.0.7-macOS-arm64.zip`**，解压后拖入 `/Applications`。
2. 打开 `Skypro.app`，按提示授予**屏幕录制**与**辅助功能**权限，并点击「**一键安装**」内核虚拟 HID 驱动。
3. 在「**系统设置 → 通用 → 登录项与扩展 → 驱动程序扩展**」中启用驱动扩展即自动解锁；点击面板底栏「**测试**」即可亲自对比防截屏与虚拟 HID 效果。

若 ad-hoc 签名触发 macOS 安全提示：

```bash
xattr -cr /Applications/Skypro.app
```

### 一键完整卸载

打开 Skypro 面板，点击右下角「**⋯ → 一键卸载内核驱动…**」，或运行：

```bash
sudo /Applications/Skypro.app/Contents/Resources/uninstall_vhid.sh
```

---

## 构建与测试

```bash
./build.sh        # 编译一体化 Skypro.app（含内置测试面板）与 SkyproHIDBridge
make test         # 键位映射、Karabiner v9 回环、随机 Socket 与事件分类器单元测试
make test-ui      # 在 macOS 图形会话中离屏测试日志窗口，不发送键鼠事件
make pointer-check # 在运行中的 Skypro 上分别统计虚拟 HID 开关两种状态的鼠标移动延迟
make pointer-check POINTER_MODE=vhid # 只测已开启的虚拟 HID，无需切换
make e2e          # 32 项实机端到端测试（先在 Skypro 面板点「测试」打开测试窗口）
```

`make test-ui` 用 1,200 条测试记录检查日志顺序、颜色、自动滚动和文件完整性，再验证选区、暂停滚动时的 3,000 条上限和清空行为。输出时间只衡量测试窗口的日志处理，不能用来推算鼠标延迟或屏幕帧率。

`make pointer-check` 需要终端已有输入监控权限。保持镜像配置不变，手动切换虚拟 HID，分别在桌面上连续移动鼠标。工具只读取移动事件的时间戳和应用状态，不记录坐标或更改开关。两组各收到 300 个样本或经过 90 秒后停止。结果衡量事件从时间戳到系统监听回调的耗时，不包含屏幕显示延迟。

---

## 后续规划

- [x] **Swift (SwiftUI) + OC/C 混编架构**：原生 SwiftUI 界面 + 零开销 C/OC 底层核心引擎。
- [x] **驱动离线内置打包**：`Skypro.app` 直接内置公证版 `Karabiner-DriverKit-VirtualHIDDevice-9.0.0.pkg`，免联网一键安装与卸载。
- [ ] **独立自研 Skypro DriverKit `.dext`**：获批 Apple `com.apple.developer.driverkit.family.hid.virtual.device` 权限后切换为完全自研内核扩展。

---

## 开发者与贡献者

感谢以下开发者对 Skypro 的代码贡献：

- [@tu95](https://github.com/tu95) — 项目发起与维护
- [@sangcodex](https://github.com/sangcodex) — 驱动打包校验与原子缓存、CI 检查、安装/卸载脚本与管道稳定性修复（PR #1, #2, #6, #7）
- [@Astro0701](https://github.com/Astro0701) — macOS 15+ 防截屏抓帧修复、IPC/Socket 权限加固与核心状态机稳定性（PR #4）
- [@hnzqcxy](https://github.com/hnzqcxy)（Zoss）— 恢复 macOS 音量键与亮度键系统响应（PR #8）
- [@yishu-ziyu](https://github.com/yishu-ziyu)（yishu）— 跳过标准输入法进程合成事件，避免虚拟键盘卡修饰键（PR #9）
- [@wmc837911722-del](https://github.com/wmc837911722-del) — 菜单栏面板版本比较、系统语言缓存与几何定位性能优化方案（Issue #13, PR #14）

---

## 致谢与出处

Skypro 的内核虚拟 HID 能力内置并基于 **[Karabiner-DriverKit-VirtualHIDDevice](https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice)**（`v9.0.0`）实现。该 Apple 公证的开源 DriverKit 虚拟 HID 驱动由 **Fumihiko Takayama（[pqrs-org](https://github.com/pqrs-org)）** 开发并以 Public Domain 开源发布——谨向 Karabiner-Elements 团队致敬，让现代 macOS 无需关闭 SIP 也能原生构建内核级虚拟键鼠！

---

## 文档与协议

- [macOS 版本兼容矩阵](docs/COMPATIBILITY.md) · [贡献指南与红线](CONTRIBUTING.md) · [内核虚拟 HID 详解](docs/KERNEL_VHID.md) · [随机控制 Socket 接口](docs/CONTROL_API.md)
- 100% 本地运行，零数据上传。基于 [MIT](LICENSE) 协议开源。
