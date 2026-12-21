# macOS 版本兼容性管理 / Compatibility Matrix

Skypro 将所有跨 macOS 版本的底层差异集中收口在 [`src/common/sd_macos_compat.h`](../src/common/sd_macos_compat.h) 与 [`src/common/sd_macos_compat.m`](../src/common/sd_macos_compat.m)，启动时会在日志中输出当前系统版本与命中的策略摘要（如 `macOS 15.8.0 (slsCaptureOpts=0x5, sysDefSessionTap=1)`）。

---

## 支持矩阵

| macOS 版本 | 支持状态 | SkyLight 抓帧选项 (`slsCaptureOpts`) | 媒体/亮度键 (`SystemDefined`) | 驱动要求 | 说明 |
|---|---|---|---|---|---|
| **macOS 12 Monterey 及更早** | ❌ 不支持 | — | — | 不兼容 | 内置 `Karabiner-DriverKit-VirtualHIDDevice v9.0.0` 要求 `minos 13.0` / DriverKit `22.0` |
| **macOS 13 Ventura** | ✅ 支持 | `0x4` | Annotated 排除，Session 标准化 | v9.0.0 (DriverKit) | Apple Silicon (`arm64`) |
| **macOS 14 Sonoma** | ✅ 支持 | `0x4` | Annotated 排除，Session 标准化 | v9.0.0 (DriverKit) | Apple Silicon (`arm64`) |
| **macOS 15 Sequoia (含 15.8+)** | ✅ 支持 | **`0x5`** | Annotated 排除，Session 标准化 | v9.0.0 (DriverKit) | macOS 15+ 使用 `0x4` 会返回透明空帧，必须加 bit 0 (`0x5`) |
| **macOS 26+ (最新预览/正式版)** | ✅ 支持 | **`0x5`** | Annotated 排除，Session 标准化 | v9.0.0 (DriverKit) | 已实测恢复 F1/F2 亮度键与 F11/F12 音量键原生响应 |

---

## 芯片架构说明

- **Apple Silicon (`arm64`)**：M1 / M2 / M3 / M4 官方支持。
- **Intel (`x86_64`)**：当前 Release 仅编译 `arm64`。内置的 `Karabiner-DriverKit-VirtualHIDDevice v9.0.0` 本身为 `x86_64 + arm64` 通用二进制；若后续面向 macOS 13+ Intel Mac 提供通用包，可直接在 `build.sh` 开启 Universal 构建。

---

## 新增版本兼容策略规范

遇到新的 macOS 版本行为变化时，按以下 3 步变更：
1. 在 `src/common/sd_macos_compat.h/.m` 中新增明确命名的策略函数，并使用 `@available` / `sdMacOSIsAtLeast` 做版本门控；
2. 将策略状态写入 `sdMacOSCompatSummary()` 以便用户复制日志一眼定位；
3. 更新本表格并附上实测的完整 macOS 版本号（`sw_vers`）。
